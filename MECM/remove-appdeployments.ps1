<#
.SYNOPSIS
    Remove all deployments for a specific MECM application.
.DESCRIPTION
    Queries all deployments for the given application name, displays them
    for review, then removes them after confirmation.
.PARAMETER ApplicationName
    Exact application name as shown in the MECM console.
.PARAMETER SiteCode
    3-character MECM site code.
.PARAMETER SMSProvider
    SMS Provider server hostname.
.PARAMETER Force
    Skip confirmation prompt and remove immediately.
.PARAMETER WhatIf
    Show what would be removed without actually removing.
.EXAMPLE
    .\remove-appdeployments.ps1 -ApplicationName "VMware Tools 13.0.5" -SiteCode "PS1" -SMSProvider "sccm01.contoso.com" -Force
#>
param(
    [Parameter(Mandatory)][string]$ApplicationName,
    [Parameter(Mandatory)][string]$SiteCode,
    [Parameter(Mandatory)][string]$SMSProvider,
    [switch]$Force,
    [switch]$WhatIf
)

# Connect to CM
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
    # Verify app exists
    $app = Get-CMApplication -Name $ApplicationName -ErrorAction SilentlyContinue
    if (-not $app) {
        Write-Host "`nApplication not found: $ApplicationName" -ForegroundColor Red
        return
    }

    Write-Host "`nApplication: $($app.LocalizedDisplayName) v$($app.SoftwareVersion)" -ForegroundColor Cyan

    # Get all deployments
    $deployments = Get-CMApplicationDeployment -Name $ApplicationName -ErrorAction Stop
    if (-not $deployments -or $deployments.Count -eq 0) {
        Write-Host "No deployments found for this application." -ForegroundColor Yellow
        return
    }

    # Display all deployments
    Write-Host "`nFound $($deployments.Count) deployment(s):`n" -ForegroundColor Yellow
    Write-Host ("{0,-4} {1,-40} {2,-12} {3,-20}" -f "#", "Collection", "Purpose", "Created")
    Write-Host ("{0,-4} {1,-40} {2,-12} {3,-20}" -f "--", "----------", "-------", "-------")

    $i = 0
    foreach ($d in $deployments) {
        $i++
        $purpose = if ($d.OfferTypeID -eq 0) { 'Required' } else { 'Available' }
        $created = $d.CreationTime.ToString('yyyy-MM-dd HH:mm')
        Write-Host ("{0,-4} {1,-40} {2,-12} {3,-20}" -f $i, $d.CollectionName, $purpose, $created)
    }

    if ($WhatIf) {
        Write-Host "`n[WhatIf] Would remove $($deployments.Count) deployment(s). No changes made." -ForegroundColor Cyan
        return
    }

    # Confirm (skip if -Force)
    if (-not $Force) {
        Write-Host ""
        $confirm = Read-Host "Remove all $($deployments.Count) deployments of site $SiteCode on ${SMSProvider}? (YES to confirm)"
        if ($confirm -ne 'YES') {
            Write-Host "Cancelled." -ForegroundColor Yellow
            return
        }
    }

    # Remove
    Write-Host ""
    $removed = 0
    $failed = 0
    foreach ($d in $deployments) {
        try {
            Remove-CMApplicationDeployment -InputObject $d -Force -ErrorAction Stop
            Write-Host "  Removed: $($d.CollectionName)" -ForegroundColor Green
            $removed++
        }
        catch {
            Write-Host "  FAILED:  $($d.CollectionName) - $_" -ForegroundColor Red
            $failed++
        }
    }

    Write-Host "`nDone. Removed: $removed, Failed: $failed" -ForegroundColor $(if ($failed -eq 0) { 'Green' } else { 'Yellow' })
}
finally {
    Exit-CMSiteDrive
    if (Test-Path -LiteralPath $originalLocation.Path) { Set-Location -LiteralPath $originalLocation.Path }
}
