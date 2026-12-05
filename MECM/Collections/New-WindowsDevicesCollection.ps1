<#
.SYNOPSIS
    Creates an MECM device collection containing all Windows hosts (client + server),
    intended as the universal deploy target for fleet-wide CI/CB baselines.

.DESCRIPTION
    Creates a query-based collection:

      "All Windows Devices" - any host whose Win32_OperatingSystem.Caption contains
                              "Windows" (ProductType 1, 2, or 3).

    Most hardening / compliance baselines in MECM\CI-CB apply to every managed Windows
    host regardless of role -- WDigest, LSA Protection, NTLM, SMB signing, anonymous
    enumeration, UAC remote restriction, AlwaysInstallElevated, script block logging,
    autorun, RDP NLA/TLS. Rather than mint a near-identical collection per control, point
    them all at this one. Use New-OSClassCollections.ps1 instead when a control needs a
    different value per client vs. server (e.g. Delivery Optimization DODownloadMode).

    The built-in "All Systems" also contains non-Windows and unknown/agentless resources;
    this collection narrows to actual Windows OS hosts so baseline compliance numbers are
    not diluted.

    Membership refresh: incremental enabled (so newly inventoried hosts populate fast),
    plus a daily full evaluation.

.PARAMETER SiteCode
    MECM site code.

.PARAMETER SiteServer
    MECM site server FQDN.

.PARAMETER LimitingCollectionName
    Parent / limiting collection. Default: "All Systems".

.PARAMETER CollectionName
    Name for the collection. Default: "All Windows Devices".

.EXAMPLE
    .\New-WindowsDevicesCollection.ps1 -SiteCode MCM -SiteServer CM01.contoso.local
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string]$SiteCode,

    [Parameter(Mandatory)]
    [string]$SiteServer,

    [string]$LimitingCollectionName = 'All Systems',

    [string]$CollectionName = 'All Windows Devices'
)

$ErrorActionPreference = 'Stop'

# ============================================================================
# WQL query
# ============================================================================

$WindowsQuery = @'
SELECT DISTINCT SMS_R_SYSTEM.ResourceID, SMS_R_SYSTEM.ResourceType, SMS_R_SYSTEM.Name, SMS_R_SYSTEM.SMSUniqueIdentifier, SMS_R_SYSTEM.ResourceDomainORWorkgroup, SMS_R_SYSTEM.Client
FROM SMS_R_System
INNER JOIN SMS_G_System_OPERATING_SYSTEM ON SMS_G_System_OPERATING_SYSTEM.ResourceID = SMS_R_System.ResourceId
WHERE SMS_G_System_OPERATING_SYSTEM.Caption LIKE "%Windows%"
'@

# ============================================================================
# Connect to MECM
# ============================================================================

$modulePath = Join-Path (Split-Path $ENV:SMS_ADMIN_UI_PATH -Parent) "ConfigurationManager.psd1"
if (-not (Get-Module ConfigurationManager -ErrorAction SilentlyContinue)) {
    if (Test-Path $modulePath) {
        # The module makes a site drive for each saved connection of the console while it loads. Two saved
        # connections of one site give "A drive with the name '<code>' already exists". That error must not
        # stop the work. The cmdlets decide.
        Import-Module $modulePath -ErrorAction SilentlyContinue -ErrorVariable importErrors
        if (-not (Get-Command -Name Get-CMSite -ErrorAction SilentlyContinue)) {
            throw ('The ConfigurationManager module did not load from {0}. {1}' -f $modulePath, (@($importErrors) -join '; '))
        }
    }
    else {
        throw "ConfigurationManager module not found. Run this from a machine with the MECM admin console installed."
    }
}

$OriginalLocation = Get-Location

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

Enter-CMSiteDrive -SiteCode $SiteCode -Server $SiteServer

try {
    $dailySchedule = New-CMSchedule -RecurInterval Days -RecurCount 1

    Write-Host "Creating collection: $CollectionName"

    New-CMDeviceCollection `
        -Name $CollectionName `
        -LimitingCollectionName $LimitingCollectionName `
        -RefreshType Both `
        -RefreshSchedule $dailySchedule `
        -Comment "All Windows OS hosts (Win32_OperatingSystem Caption LIKE '%Windows%'). Universal deploy target for fleet-wide CI/CB baselines. Auto-populated via WQL against SMS_G_System_OPERATING_SYSTEM." | Out-Null

    Add-CMDeviceCollectionQueryMembershipRule `
        -CollectionName $CollectionName `
        -QueryExpression $WindowsQuery `
        -RuleName 'Windows OS (Caption LIKE %Windows%)'

    Write-Host "  Created and query rule attached." -ForegroundColor Green

    Write-Host ""
    Write-Host "Triggering initial collection evaluation..."
    Invoke-CMCollectionUpdate -Name $CollectionName
    Write-Host "  Evaluation queued. Membership populates within a few minutes." -ForegroundColor Green

    Write-Host ""
    Write-Host "=== Summary ===" -ForegroundColor Cyan
    Write-Host "Limiting collection: $LimitingCollectionName"
    Write-Host "Collection:          $CollectionName"
    Write-Host "Refresh:             Incremental + Daily full"
    Write-Host ""
    Write-Host "Next:" -ForegroundColor Yellow
    Write-Host "  Use this collection name as -CollectionName for the fleet-wide CI/CB baselines"
    Write-Host "  under MECM\CI-CB (WDigest, LSA Protection, NTLM, SMB signing, anonymous enumeration,"
    Write-Host "  UAC remote restriction, AlwaysInstallElevated, script block logging, autorun, RDP)."
}
finally {
    Set-Location $OriginalLocation
}
