<#
.SYNOPSIS
    Creates the 12 MECM device collections that map 1:1 to the New-SpecExecBitmask.ps1
    permutations: CPU vendor x Hyper-Threading state x host role.

.DESCRIPTION
    Creates query-based collections for every combination of:

      Vendor:  Intel (SMS_G_System_PROCESSOR.Manufacturer = GenuineIntel)
               AMD   (SMS_G_System_PROCESSOR.Manufacturer = AuthenticAMD)
      HT/SMT:  Enabled  (any processor: NumberOfLogicalProcessors > NumberOfCores)
               Disabled (all processors: NumberOfLogicalProcessors = NumberOfCores,
                         excluded from the HT-Enabled set via subquery)
      Role:    Workstations   (OS ProductType = 1)
               Servers        (ProductType 2/3, NOT a Hyper-V host)
               Hyper-V Hosts  (ProductType 2/3 with the Hyper-V server feature installed,
                               per SMS_G_System_SERVER_FEATURE)

    Default names ("SpecExec: " prefix):

      SpecExec: Workstations - Intel - HT Enabled     SpecExec: Servers - Intel - HT Enabled
      SpecExec: Workstations - Intel - HT Disabled    SpecExec: Servers - Intel - HT Disabled
      SpecExec: Workstations - AMD - HT Enabled       SpecExec: Servers - AMD - HT Enabled
      SpecExec: Workstations - AMD - HT Disabled      SpecExec: Servers - AMD - HT Disabled
      SpecExec: Hyper-V Hosts - Intel - HT Enabled    SpecExec: Hyper-V Hosts - AMD - HT Enabled
      SpecExec: Hyper-V Hosts - Intel - HT Disabled   SpecExec: Hyper-V Hosts - AMD - HT Disabled

    Deploy the remediation produced by Windows/Registry/New-SpecExecBitmask.ps1 to the matching
    collection: HT state picks the FeatureSettingsOverride value, vendor picks which CVE
    bits apply, and the Hyper-V Hosts collections take the variant that also writes
    MinVmVersionForCpuBasedMitigations.

    Hypervisor notes:
      - Only Windows Hyper-V hosts get their own collections. VMware ESXi and Xen/XenServer
        hypervisors do not run the ConfigMgr client, so they cannot be collection members;
        their speculative-execution microcode/scheduler mitigations are managed through
        vendor tooling (vCenter/VUM, XenCenter), not MECM.
      - Windows guests on any hypervisor (Hyper-V, ESXi, Xen) are ordinary devices and land
        in the Workstations/Servers collections. Their PROCESSOR inventory reflects the
        virtual CPU topology, so a guest's HT bucket describes its vCPU layout, not the
        physical host. Guest registry mitigations still apply per vendor guidance; host-side
        exposure (L1TF/MDS scheduler decisions) is fixed at the hypervisor.
      - Hyper-V detection uses SMS_G_System_SERVER_FEATURE (Name = "Hyper-V"). This class
        only exists in the site schema when the "Server Feature" hardware inventory class
        is enabled in client settings; the script preflights for it and refuses to create
        collections if it is absent, because the Servers queries also reference it (in the
        NOT IN exclusion) and every rule referencing a missing class fails WQL validation.
        If the class exists but inventory collection is later disabled, the Hyper-V
        collections drain empty and Hyper-V hosts fall through to the Servers collections.

    Membership refresh: incremental enabled (so newly inventoried hosts populate fast),
    plus a daily full evaluation.

.PARAMETER SiteCode
    MECM site code.

.PARAMETER SiteServer
    MECM site server FQDN.

.PARAMETER LimitingCollectionName
    Parent / limiting collection for all 12 collections. Default: "All Systems".
    Use a tighter limit (e.g. "All Windows Devices") to keep non-Windows or
    unmanaged endpoints out.

.PARAMETER CollectionNamePrefix
    Prefix applied to every collection name. Default: "SpecExec: ".

.EXAMPLE
    .\New-SpecExecTargetCollections.ps1 -SiteCode MCM -SiteServer CM01.contoso.local

.EXAMPLE
    .\New-SpecExecTargetCollections.ps1 -SiteCode MCM -SiteServer CM01.contoso.local -LimitingCollectionName "All Windows Devices"
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidatePattern('\A[A-Za-z0-9]{3}\z')][string]$SiteCode,

    [Parameter(Mandatory)]
    [string]$SiteServer,

    [string]$LimitingCollectionName = 'All Systems',

    [string]$CollectionNamePrefix = 'SpecExec: '
)

$ErrorActionPreference = 'Stop'

# ============================================================================
# WQL builder
# ============================================================================

$SelectClause = @'
SELECT DISTINCT SMS_R_SYSTEM.ResourceID, SMS_R_SYSTEM.ResourceType, SMS_R_SYSTEM.Name, SMS_R_SYSTEM.SMSUniqueIdentifier, SMS_R_SYSTEM.ResourceDomainORWorkgroup, SMS_R_SYSTEM.Client
FROM SMS_R_System
INNER JOIN SMS_G_System_PROCESSOR ON SMS_G_System_PROCESSOR.ResourceID = SMS_R_System.ResourceId
INNER JOIN SMS_G_System_OPERATING_SYSTEM ON SMS_G_System_OPERATING_SYSTEM.ResourceID = SMS_R_System.ResourceId
'@

# Any-processor HT-enabled set; the HT-Disabled predicate excludes it so multi-socket
# boxes with mixed inventory rows never land in both buckets.
$HtEnabledSubquery = @'
SELECT SMS_R_SYSTEM.ResourceID FROM SMS_R_System
    INNER JOIN SMS_G_System_PROCESSOR ON SMS_G_System_PROCESSOR.ResourceID = SMS_R_System.ResourceId
    WHERE SMS_G_System_PROCESSOR.NumberOfLogicalProcessors > SMS_G_System_PROCESSOR.NumberOfCores
'@

$HyperVSubquery = @'
SELECT SMS_R_SYSTEM.ResourceID FROM SMS_R_System
    INNER JOIN SMS_G_System_SERVER_FEATURE ON SMS_G_System_SERVER_FEATURE.ResourceID = SMS_R_System.ResourceId
    WHERE SMS_G_System_SERVER_FEATURE.Name = "Hyper-V"
'@

function New-SpecExecWql {
    param(
        [ValidateSet('Intel', 'AMD')]
        [string]$Vendor,

        [ValidateSet('Workstation', 'Server', 'HyperVHost')]
        [string]$Role,

        [bool]$HtEnabled
    )

    $vendorString = if ($Vendor -eq 'Intel') { 'GenuineIntel' } else { 'AuthenticAMD' }

    $where = @("SMS_G_System_PROCESSOR.Manufacturer = `"$vendorString`"")

    switch ($Role) {
        'Workstation' {
            $where += 'SMS_G_System_OPERATING_SYSTEM.ProductType = 1'
        }
        'Server' {
            $where += '(SMS_G_System_OPERATING_SYSTEM.ProductType = 2 OR SMS_G_System_OPERATING_SYSTEM.ProductType = 3)'
            $where += "SMS_R_System.ResourceId NOT IN (`n$HyperVSubquery)"
        }
        'HyperVHost' {
            $where += '(SMS_G_System_OPERATING_SYSTEM.ProductType = 2 OR SMS_G_System_OPERATING_SYSTEM.ProductType = 3)'
            $where += "SMS_R_System.ResourceId IN (`n$HyperVSubquery)"
        }
    }

    if ($HtEnabled) {
        $where += 'SMS_G_System_PROCESSOR.NumberOfLogicalProcessors > SMS_G_System_PROCESSOR.NumberOfCores'
    }
    else {
        $where += 'SMS_G_System_PROCESSOR.NumberOfLogicalProcessors = SMS_G_System_PROCESSOR.NumberOfCores'
        $where += "SMS_R_System.ResourceId NOT IN (`n$HtEnabledSubquery)"
    }

    "$SelectClause`nWHERE " + ($where -join "`nAND ")
}

# ============================================================================
# Collection matrix
# ============================================================================

$roleLabels = @{
    Workstation = 'Workstations'
    Server      = 'Servers'
    HyperVHost  = 'Hyper-V Hosts'
}

$roleComments = @{
    Workstation = 'workstation OS (ProductType 1)'
    Server      = 'server OS (ProductType 2/3) without the Hyper-V role'
    HyperVHost  = 'server OS (ProductType 2/3) with the Hyper-V server feature installed; also needs MinVmVersionForCpuBasedMitigations'
}

$Matrix = foreach ($role in 'Workstation', 'Server', 'HyperVHost') {
    foreach ($vendor in 'Intel', 'AMD') {
        foreach ($ht in $true, $false) {
            $htLabel = if ($ht) { 'HT Enabled' } else { 'HT Disabled' }
            [pscustomobject]@{
                Name     = '{0}{1} - {2} - {3}' -f $CollectionNamePrefix, $roleLabels[$role], $vendor, $htLabel
                Query    = New-SpecExecWql -Vendor $vendor -Role $role -HtEnabled $ht
                RuleName = '{0} {1} {2}' -f $vendor, $roleLabels[$role], $htLabel
                Comment  = 'Speculative-execution mitigation target: {0} CPUs, Hyper-Threading {1}, {2}. Auto-populated via WQL against SMS_G_System_PROCESSOR / SMS_G_System_OPERATING_SYSTEM{3}. Deploy the matching Windows/Registry/New-SpecExecBitmask.ps1 output here.' -f `
                    $vendor,
                    $(if ($ht) { 'enabled' } else { 'disabled' }),
                    $roleComments[$role],
                    $(if ($role -ne 'Workstation') { ' / SMS_G_System_SERVER_FEATURE' } else { '' })
            }
        }
    }
}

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

function Resolve-CMSiteHostName {
    # The full DNS name of a computer name, or nothing when the lookup fails.
    param([Parameter(Mandatory)][string]$Name)
    try { ([string][System.Net.Dns]::GetHostEntry($Name).HostName).TrimEnd('.') }
    catch { Write-Verbose "DNS gives no answer for $Name. $($_.Exception.Message)" }
}

function Enter-CMSiteDrive {
    # The console can save one site code for two servers, so the drive that exists can name the other one. The caller
    # changes nothing unless this function returns: the drive names the server that was asked for, its connection is to
    # the site that was asked for, and the site answers. The caller runs Exit-CMSiteDrive at its end, which removes a
    # drive that was made here and puts back a drive that was replaced here.
    param(
        [Parameter(Mandatory)][ValidatePattern('\A[A-Za-z0-9]{3}\z')][string]$SiteCode,
        [Parameter(Mandatory)][string]$Server
    )
    $wanted = $Server.Trim().TrimEnd('\', '.')
    $previous = Get-Location
    $script:ReplacedSiteDrive = $null
    $script:CreatedSiteDrive = $null
    try {
        $drive = Get-PSDrive -Name $SiteCode -PSProvider CMSite -ErrorAction SilentlyContinue
        $expected = $wanted
        if ($drive) {
            $named = ([string]$drive.Root).Trim().TrimEnd('\', '.')
            # The drive also stays when it names the server in the other form: DNS completes the short name to the full
            # name, and the connection of the drive is to that computer. DNS alone does not show where an open drive goes.
            if ($named -ne $wanted -and $named.Contains('.') -ne $wanted.Contains('.')) {
                if ($named.Contains('.')) { $full = $named; $short = $wanted } else { $full = $wanted; $short = $named }
                if (($full -split '\.')[0] -eq $short -and (Resolve-CMSiteHostName -Name $short) -eq $full) {
                    $connectedTo = ''
                    try { $connectedTo = ([string]$drive.Connection.NamedValueDictionary['ProviderMachineName']).TrimEnd('.') }
                    catch { Write-Verbose "The drive ${SiteCode}: does not show its server. $($_.Exception.Message)" }
                    if ($connectedTo -eq $full) { $expected = $named }
                }
            }
        }
        if ($drive -and ([string]$drive.Root).Trim().TrimEnd('\', '.') -ne $expected) {
            $old = [string]$drive.Root
            if ($previous.Drive.Name -eq $SiteCode) { Set-Location -LiteralPath $env:SystemRoot }
            Remove-PSDrive -LiteralName $SiteCode -PSProvider CMSite -Force -WhatIf:$false -Confirm:$false -ErrorAction Stop
            $script:ReplacedSiteDrive = [pscustomobject]@{ Name = $SiteCode; Root = $old; Description = [string]$drive.Description; Credential = $drive.Credential; Server = $wanted }
            Write-Warning "The drive ${SiteCode}: names $old. It names $wanted until this script ends."
            $drive = $null
        }
        if (-not $drive) {
            New-PSDrive -Name $SiteCode -PSProvider CMSite -Root $wanted -Scope Global -WhatIf:$false -Confirm:$false -ErrorAction Stop | Out-Null
            $script:CreatedSiteDrive = $SiteCode
        }
        Set-Location -LiteralPath "${SiteCode}:\" -ErrorAction Stop
        $root = ([string](Get-PSDrive -Name $SiteCode -PSProvider CMSite -ErrorAction Stop).Root).Trim().TrimEnd('\', '.')
        if ($root -ne $expected) { throw "The drive ${SiteCode}: names the server '$root'." }
        # The name of a drive does not choose the site: the connection is to the site of the SMS Provider. A server of
        # a central administration site also returns the record of a child site, so the record alone proves nothing.
        $site = @(Invoke-CMWmiQuery -Query 'SELECT * FROM SMS_Identification' -WhatIf:$false -Confirm:$false -ErrorAction Stop)
        $connected = if ($site.Count -gt 0) { [string]$site[0].ThisSiteCode } else { '' }
        if ($connected -ne $SiteCode) { throw "The site code asked for is $SiteCode, but the connection to $wanted is to site '$connected'." }
        if (-not (Get-CMSite -SiteCode $SiteCode -ErrorAction Stop)) { throw "The server returns no site $SiteCode." }
    }
    catch {
        $reason = $_.Exception.Message
        $replaced = $script:ReplacedSiteDrive
        Exit-CMSiteDrive -Location $previous
        $unchanged = 'Nothing was changed.'
        if ($replaced -and $script:ReplacedSiteDrive) { $unchanged = "Nothing was changed in the site. The drive ${SiteCode}: for $($replaced.Root) is not restored in this PowerShell session." }
        throw "Cannot use site $SiteCode on $wanted. $unchanged $reason"
    }
    Write-Host "Site $SiteCode on $wanted."
}

function Exit-CMSiteDrive {
    # Removes the drive that Enter-CMSiteDrive made and puts back the drive that it replaced, so the PowerShell session
    # of the caller keeps the drives that it had. Then goes back to Location, but not onto a replaced drive that is not
    # restored: the same path is then on the other server.
    param($Location)
    $replaced = $script:ReplacedSiteDrive
    $code = if ($replaced) { $replaced.Name } else { $script:CreatedSiteDrive }
    if ($code) {
        try {
            if ((Get-Location).Drive.Name -eq $code) { Set-Location -LiteralPath $env:SystemRoot }
            if (Get-PSDrive -Name $code -PSProvider CMSite -ErrorAction SilentlyContinue) {
                Remove-PSDrive -LiteralName $code -PSProvider CMSite -Force -WhatIf:$false -Confirm:$false -ErrorAction Stop
            }
            $script:CreatedSiteDrive = $null
            if ($replaced) {
                $parameters = @{ Name = $code; PSProvider = 'CMSite'; Root = $replaced.Root; Description = $replaced.Description; Scope = 'Global' }
                if ($replaced.Credential -and $replaced.Credential.UserName) { $parameters.Credential = $replaced.Credential }
                New-PSDrive @parameters -WhatIf:$false -Confirm:$false -ErrorAction Stop | Out-Null
                # The record goes only now: until the drive is back, it is the only note of what the session had.
                $script:ReplacedSiteDrive = $null
                Write-Host "The drive ${code}: names $($replaced.Root) again."
            }
        }
        catch {
            if ($replaced) {
                $command = "New-PSDrive -Name $code -PSProvider CMSite -Root '$($replaced.Root)' -Scope Global"
                if ($replaced.Credential -and $replaced.Credential.UserName) { $command += ' -Credential (Get-Credential)' }
                Write-Warning "The drive ${code}: named $($replaced.Root) before this script used $($replaced.Server). It was not restored. $($_.Exception.Message) To get it back, run this command, not the script: $command (first run Remove-PSDrive -Name $code if the drive is there)."
            }
            else { Write-Warning "This script made the drive ${code}: and did not remove it. $($_.Exception.Message) To remove it, run: Remove-PSDrive -Name $code -PSProvider CMSite" }
        }
    }
    if ($Location -and -not ($script:ReplacedSiteDrive -and $Location.Drive.Name -eq $code) -and (Test-Path -LiteralPath $Location.Path)) {
        Set-Location -LiteralPath $Location.Path
    }
}

Enter-CMSiteDrive -SiteCode $SiteCode -Server $SiteServer

try {
    # ========================================================================
    # Preflight: SMS_G_System_SERVER_FEATURE must exist in the site schema.
    # 8 of the 12 queries reference it; a missing class fails WQL validation
    # on every one of them, so bail before creating anything.
    # ========================================================================

    try {
        $cimSession = New-CimSession -ComputerName $SiteServer
        try {
            $serverFeatureClass = Get-CimClass -CimSession $cimSession -Namespace "root\sms\site_$SiteCode" -ClassName 'SMS_G_System_SERVER_FEATURE' -ErrorAction SilentlyContinue
        }
        finally {
            Remove-CimSession -CimSession $cimSession
        }
        if (-not $serverFeatureClass) {
            throw "SMS_G_System_SERVER_FEATURE not found in root\sms\site_$SiteCode on $SiteServer. Enable the 'Server Feature' hardware inventory class (Client Settings > Hardware Inventory > Set Classes), wait for a server inventory cycle, then rerun."
        }
    }
    catch [Microsoft.Management.Infrastructure.CimException] {
        Write-Warning "Could not query $SiteServer via CIM to preflight SMS_G_System_SERVER_FEATURE ($($_.Exception.Message)). Continuing; if the class is missing, rule creation fails with a WQL validation error."
    }

    # ========================================================================
    # Refresh schedule: daily full evaluation (incremental also enabled below)
    # ========================================================================

    $dailySchedule = New-CMSchedule -RecurInterval Days -RecurCount 1

    # ========================================================================
    # Create each collection in the matrix
    # ========================================================================

    # CM cmdlets do not reliably honor $ErrorActionPreference; every call
    # passes -ErrorAction Stop explicitly and failures are caught per entry
    # so one bad collection cannot silently end the run.
    Write-Host "Matrix entries to create: $(@($Matrix).Count)"
    $failures = @()

    foreach ($entry in $Matrix) {
        Write-Host "Creating collection: $($entry.Name)"

        try {
            if (Get-CMDeviceCollection -Name $entry.Name -ErrorAction Stop) {
                Write-Host "  Already exists, skipping." -ForegroundColor Yellow
                continue
            }

            New-CMDeviceCollection `
                -Name $entry.Name `
                -LimitingCollectionName $LimitingCollectionName `
                -RefreshType Both `
                -RefreshSchedule $dailySchedule `
                -Comment $entry.Comment `
                -ErrorAction Stop | Out-Null

            Add-CMDeviceCollectionQueryMembershipRule `
                -CollectionName $entry.Name `
                -QueryExpression $entry.Query `
                -RuleName $entry.RuleName `
                -ErrorAction Stop

            Write-Host "  Created and query rule attached." -ForegroundColor Green
        }
        catch {
            $failures += $entry.Name
            Write-Host "  FAILED: $($_.Exception.Message)" -ForegroundColor Red
        }
    }

    # ========================================================================
    # Trigger initial population
    # ========================================================================

    Write-Host ""
    Write-Host "Triggering initial collection evaluation..."

    foreach ($entry in $Matrix) {
        if ($failures -notcontains $entry.Name) {
            Invoke-CMCollectionUpdate -Name $entry.Name -ErrorAction SilentlyContinue
        }
    }

    Write-Host "  Evaluation queued. Membership populates within a few minutes." -ForegroundColor Green

    # ========================================================================
    # Verify server-side: every matrix name must exist as a collection
    # ========================================================================

    Write-Host ""
    Write-Host "=== Verification (server-side) ===" -ForegroundColor Cyan
    $missing = @()
    foreach ($entry in $Matrix) {
        $exists = Get-CMDeviceCollection -Name $entry.Name -ErrorAction SilentlyContinue
        if ($exists) {
            Write-Host "  OK      $($entry.Name)"
        }
        else {
            $missing += $entry.Name
            Write-Host "  MISSING $($entry.Name)" -ForegroundColor Red
        }
    }

    Write-Host ""
    Write-Host "=== Summary ===" -ForegroundColor Cyan
    Write-Host "Limiting collection: $LimitingCollectionName"
    Write-Host "Exist on site:       $(@($Matrix).Count - $missing.Count) of $(@($Matrix).Count)"
    Write-Host "Refresh:             Incremental + Daily full"
    if ($failures.Count -gt 0) {
        Write-Host "Failed this run:     $($failures -join '; ')" -ForegroundColor Red
    }
    if ($missing.Count -gt 0) {
        Write-Host ""
        Write-Warning "Not all collections exist. Rerun after fixing the FAILED errors above; existing collections are skipped."
    }
    Write-Host ""
    Write-Host "Next:" -ForegroundColor Yellow
    Write-Host "  1. Wait a few minutes, then verify membership counts in the console."
    Write-Host "  2. Sanity-check the Hyper-V Hosts collections: if empty despite known hosts,"
    Write-Host "     confirm the Server Feature hardware inventory class is enabled."
    Write-Host "  3. Generate one remediation script per collection with Windows/Registry/New-SpecExecBitmask.ps1"
    Write-Host "     (HT state + vendor CVEs; check the Hyper-V box for the Hyper-V Hosts collections)"
    Write-Host "     and deploy each to its matching collection."
}
finally {
    Exit-CMSiteDrive -Location $OriginalLocation
}
