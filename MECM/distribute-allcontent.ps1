<#
.SYNOPSIS
    Distribute content for every MECM application to a distribution point group.
.DESCRIPTION
    Iterates every CM application returned by Get-CMApplication and invokes
    Start-CMContentDistribution to the specified DP group. Treats "has
    already been targeted" as a non-error (idempotent re-run).
.PARAMETER DistributionPointGroupName
    Name of the DP group to distribute content to.
.PARAMETER SiteCode
    3-character MECM site code.
.PARAMETER SMSProvider
    SMS Provider server hostname.
.PARAMETER NamePattern
    Optional regex to filter which applications to distribute by
    LocalizedDisplayName. Default: distribute all.
.EXAMPLE
    .\distribute-allcontent.ps1 -DistributionPointGroupName 'All DPs' -SiteCode 'PS1' -SMSProvider 'sccm01.contoso.com'
.EXAMPLE
    .\distribute-allcontent.ps1 -DistributionPointGroupName 'All DPs' -SiteCode 'PS1' -SMSProvider 'sccm01.contoso.com' -NamePattern '^M365 '
#>
param(
    [Parameter(Mandatory)][string]$DistributionPointGroupName,
    [Parameter(Mandatory)][string]$SiteCode,
    [Parameter(Mandatory)][string]$SMSProvider,
    [string]$NamePattern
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
    # The caller runs Exit-CMSiteDrive at its end, which puts back a drive that was replaced here.
    param(
        [Parameter(Mandatory)][string]$SiteCode,
        [Parameter(Mandatory)][string]$Server
    )
    $wanted = $Server.Trim().TrimEnd('\', '.')
    $previous = Get-Location
    $script:ReplacedSiteDrive = $null
    $made = $false
    try {
        $drive = Get-PSDrive -Name $SiteCode -PSProvider CMSite -ErrorAction SilentlyContinue
        if ($drive -and ([string]$drive.Root).Trim().TrimEnd('\', '.') -ne $wanted) {
            $old = [string]$drive.Root
            if ($previous.Drive.Name -eq $SiteCode) { Set-Location -LiteralPath $env:SystemRoot }
            Remove-PSDrive -Name $SiteCode -Force -WhatIf:$false -Confirm:$false -ErrorAction Stop
            $script:ReplacedSiteDrive = [pscustomobject]@{ Name = $SiteCode; Root = $old; Description = [string]$drive.Description; Credential = $drive.Credential; Server = $wanted }
            Write-Warning "The drive ${SiteCode}: names $old. It names $wanted until this script ends."
            $drive = $null
        }
        if (-not $drive) {
            New-PSDrive -Name $SiteCode -PSProvider CMSite -Root $wanted -Scope Global -WhatIf:$false -Confirm:$false -ErrorAction Stop | Out-Null
            $made = $true
        }
        Set-Location -LiteralPath "${SiteCode}:\" -ErrorAction Stop
        $root = ([string](Get-PSDrive -Name $SiteCode -PSProvider CMSite -ErrorAction Stop).Root).Trim().TrimEnd('\', '.')
        if ($root -ne $wanted) { throw "The drive ${SiteCode}: names the server '$root'." }
        if (-not (Get-CMSite -SiteCode $SiteCode -ErrorAction Stop)) { throw "The server returns no site $SiteCode." }
    }
    catch {
        $reason = $_.Exception.Message
        if ($made) {
            Set-Location -LiteralPath $env:SystemRoot
            Remove-PSDrive -Name $SiteCode -Force -WhatIf:$false -Confirm:$false -ErrorAction SilentlyContinue
        }
        $replaced = $script:ReplacedSiteDrive
        Exit-CMSiteDrive
        $unchanged = 'Nothing was changed.'
        $restored = $true
        if ($replaced) {
            $kept = Get-PSDrive -Name $SiteCode -PSProvider CMSite -ErrorAction SilentlyContinue
            $restored = $kept -and ([string]$kept.Root) -eq $replaced.Root
            if (-not $restored) { $unchanged = "Nothing was changed in the site. The drive ${SiteCode}: for $($replaced.Root) is not restored in this PowerShell session." }
        }
        if (($restored -or $previous.Drive.Name -ne $SiteCode) -and (Test-Path -LiteralPath $previous.Path)) { Set-Location -LiteralPath $previous.Path }
        throw "Cannot use site $SiteCode on $wanted. $unchanged $reason"
    }
    Write-Host "Site $SiteCode on $wanted."
}

function Exit-CMSiteDrive {
    # Puts back the drive that Enter-CMSiteDrive replaced, so an open console session stays on its own server.
    $replaced = $script:ReplacedSiteDrive
    if (-not $replaced) { return }
    $script:ReplacedSiteDrive = $null
    $code = $replaced.Name
    try {
        if ((Get-Location).Drive.Name -eq $code) { Set-Location -LiteralPath $env:SystemRoot }
        if (Get-PSDrive -Name $code -PSProvider CMSite -ErrorAction SilentlyContinue) {
            Remove-PSDrive -Name $code -Force -WhatIf:$false -Confirm:$false -ErrorAction Stop
        }
        $parameters = @{ Name = $code; PSProvider = 'CMSite'; Root = $replaced.Root; Description = $replaced.Description; Scope = 'Global' }
        if ($replaced.Credential -and $replaced.Credential.UserName) { $parameters.Credential = $replaced.Credential }
        New-PSDrive @parameters -WhatIf:$false -Confirm:$false -ErrorAction Stop | Out-Null
        Write-Host "The drive ${code}: names $($replaced.Root) again."
    }
    catch {
        Write-Warning "The drive ${code}: named $($replaced.Root) before this script used $($replaced.Server). It was not restored. $($_.Exception.Message)"
    }
}

$originalLocation = Get-Location
Enter-CMSiteDrive -SiteCode $SiteCode -Server $SMSProvider

try {
    $apps = Get-CMApplication -Fast | Sort-Object LocalizedDisplayName
    if ($NamePattern) {
        $apps = $apps | Where-Object { $_.LocalizedDisplayName -match $NamePattern }
    }

    $ok = 0; $already = 0; $fail = 0
    foreach ($app in $apps) {
        $name = $app.LocalizedDisplayName
        try {
            Start-CMContentDistribution -ApplicationName $name -DistributionPointGroupName $DistributionPointGroupName -ErrorAction Stop
            Write-Host ("[OK]      {0}" -f $name); $ok++
        }
        catch {
            if ($_.Exception.Message -match 'already been targeted') {
                Write-Host ("[ALREADY] {0}" -f $name); $already++
            }
            else {
                Write-Host ("[FAIL]    {0} -- {1}" -f $name, $_.Exception.Message) -ForegroundColor Red
                $fail++
            }
        }
    }
    Write-Host ("`nSummary: {0} distributed, {1} already targeted, {2} failed" -f $ok, $already, $fail)
}
finally {
    Exit-CMSiteDrive
    if (Test-Path -LiteralPath $originalLocation.Path) { Set-Location -LiteralPath $originalLocation.Path }
}
