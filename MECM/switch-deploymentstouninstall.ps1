<#
.SYNOPSIS
    Convert every Install deployment on a collection to an Uninstall
    deployment, except apps matching a keep-installed regex.
.DESCRIPTION
    Second-pass script for cleaning up a lab test client. Removes any
    existing deployment of each app on the target collection, then creates
    a Required Uninstall deployment for that app - unless the app name
    matches $KeepInstalledPattern, in which case the current Install
    deployment is left alone. Typical keep-installed list is the
    workstation baseline (runtimes, archivers, text editors, drivers)
    whose removal would break subsequent test runs.
.PARAMETER CollectionName
    Target device collection whose deployments are being switched.
.PARAMETER SiteCode
    3-character MECM site code.
.PARAMETER SMSProvider
    SMS Provider server hostname.
.PARAMETER KeepInstalledPattern
    Regex matched against LocalizedDisplayName. Apps matching this pattern
    keep their current Install deployment and get no uninstall deployment
    created. Default: match nothing (every app is uninstalled).
.EXAMPLE
    .\switch-deploymentstouninstall.ps1 -CollectionName 'LabTest' -SiteCode 'PS1' -SMSProvider 'sccm01.contoso.com' -KeepInstalledPattern '^(7-Zip|Notepad\+\+|Microsoft Visual C\+\+|Microsoft Windows Desktop Runtime|Microsoft Edge WebView2 Runtime|Microsoft ODBC Driver|Microsoft OLE DB Driver)'
#>
param(
    [Parameter(Mandatory)][string]$CollectionName,
    [Parameter(Mandatory)][string]$SiteCode,
    [Parameter(Mandatory)][string]$SMSProvider,
    [string]$KeepInstalledPattern = '(?!x)x'  # matches nothing by default
)

$modulePath = Join-Path (Split-Path $env:SMS_ADMIN_UI_PATH -Parent) "ConfigurationManager.psd1"
if (-not (Get-Module ConfigurationManager)) {
    # The module makes a site drive for each saved connection of the console while it loads. Two saved
    # connections of one site give "A drive with the name '<code>' already exists". That error must not
    # stop the work. The cmdlets decide.
    Import-Module $modulePath -ErrorAction SilentlyContinue -ErrorVariable importErrors
    if (-not (Get-Command -Name Get-CMSite -ErrorAction SilentlyContinue)) {
        throw ('The ConfigurationManager module did not load from {0}. {1}' -f $modulePath, (@($importErrors) -join '; '))
    }
}

function Enter-CMSiteDrive {
    # The console can save one site code for two servers, so the drive that exists can name the other one. The caller
    # changes nothing unless this function returns: the drive names the server that was asked for and the site answers.
    param(
        [Parameter(Mandatory)][string]$SiteCode,
        [Parameter(Mandatory)][string]$Server
    )
    $wanted = $Server.Trim().TrimEnd('\', '.')
    $previous = Get-Location
    try {
        $drive = Get-PSDrive -Name $SiteCode -PSProvider CMSite -ErrorAction SilentlyContinue
        if ($drive -and ([string]$drive.Root).Trim().TrimEnd('\', '.') -ne $wanted) {
            if ($previous.Drive.Name -eq $SiteCode) {
                Set-Location -Path $env:SystemRoot
                $previous = Get-Location
            }
            Remove-PSDrive -Name $SiteCode -Force -WhatIf:$false -Confirm:$false -ErrorAction Stop
            $drive = $null
        }
        if (-not $drive) {
            New-PSDrive -Name $SiteCode -PSProvider CMSite -Root $wanted -Scope Global -WhatIf:$false -Confirm:$false -ErrorAction Stop | Out-Null
        }
        Set-Location -Path "${SiteCode}:\" -ErrorAction Stop
        $root = ([string](Get-PSDrive -Name $SiteCode -PSProvider CMSite -ErrorAction Stop).Root).Trim().TrimEnd('\', '.')
        if ($root -ne $wanted) { throw "The drive ${SiteCode}: names the server '$root'." }
        if (-not (Get-CMSite -SiteCode $SiteCode -ErrorAction Stop)) { throw "The server returns no site $SiteCode." }
    }
    catch {
        Set-Location -Path $previous.Path
        throw "Cannot use site $SiteCode on $wanted. Nothing was changed. $($_.Exception.Message)"
    }
    Write-Host "Site $SiteCode on $wanted."
}

$originalLocation = Get-Location
Enter-CMSiteDrive -SiteCode $SiteCode -Server $SMSProvider

try {
    $coll = Get-CMDeviceCollection -Name $CollectionName -ErrorAction SilentlyContinue
    if (-not $coll) { throw "Collection '$CollectionName' not found." }

    $apps = Get-CMApplication -Fast | Sort-Object LocalizedDisplayName
    $now  = Get-Date
    $removed = 0; $kept = 0; $uninstalled = 0; $fail = 0

    foreach ($app in $apps) {
        $name = $app.LocalizedDisplayName

        if ($name -match $KeepInstalledPattern) {
            Write-Host ("[KEEP] {0}" -f $name) -ForegroundColor DarkGray
            $kept++
            continue
        }

        try {
            $existing = Get-CMApplicationDeployment -Name $name -CollectionName $CollectionName -ErrorAction SilentlyContinue
            foreach ($d in @($existing)) {
                Remove-CMApplicationDeployment -InputObject $d -Force -ErrorAction Stop
                $removed++
            }
        }
        catch {
            Write-Host ("[WARN] remove {0}: {1}" -f $name, $_.Exception.Message) -ForegroundColor Yellow
        }

        try {
            New-CMApplicationDeployment -Name $name -CollectionName $CollectionName `
                -DeployPurpose Required -DeployAction Uninstall `
                -AvailableDateTime $now -DeadlineDateTime $now -TimeBaseOn LocalTime `
                -UserNotification DisplayAll `
                -OverrideServiceWindow $true -RebootOutsideServiceWindow $true `
                -ErrorAction Stop | Out-Null
            Write-Host ("[UNINSTALL] {0}" -f $name)
            $uninstalled++
        }
        catch {
            Write-Host ("[FAIL] {0} -- {1}" -f $name, $_.Exception.Message) -ForegroundColor Red
            $fail++
        }
    }
    Write-Host ("`nSummary: {0} install deployments removed, {1} uninstall deployments created, {2} kept installed, {3} failed" -f $removed, $uninstalled, $kept, $fail)
}
finally {
    Set-Location $originalLocation
}
