<#
.SYNOPSIS
    Part 2 of 3. Creates one device collection for every application that has installs below its deployed version.
.DESCRIPTION
    Reads the JSON file that Get-AppDeploymentVersionReport.ps1 wrote (-OutputPath) and, for every application with the
    status UPGRADE NEEDED, creates a device collection:

      Name        <Application> - LT <DisplayVersion>        for example "Contoso Viewer - LT 4.2.1"
      Membership  the WQL query rule(s) of the report: devices whose inventoried version is below the deployed version
      Updates     incremental updates OFF; full membership update every 7 days (periodic refresh, 7-day recurrence)
      Limited to  the collection that you name (-LimitingCollectionName or -LimitingCollectionId, one of them required)

    The script asks before each collection: Yes, No, Yes to All, Cancel. Every query is run on the site first; a query
    that the site rejects is not used. A collection with the same name is never changed: it is reported as existing and
    its ID is passed on to part 3 only when you ask for it there. After the run the script lists the name, collection ID
    and query of every collection, and writes them to a JSON and a CSV file that part 3 (New-AppVersionDeployments.ps1)
    reads.

    The collection starts empty and gets an update request, so the members appear within minutes.
.PARAMETER SiteCode
    3-character site code.
.PARAMETER SMSProvider
    SMS Provider server host name.
.PARAMETER ReportPath
    The JSON file of Get-AppDeploymentVersionReport.ps1.
.PARAMETER LimitingCollectionName
    Name of the device collection that limits the new collections. Required unless -LimitingCollectionId is given.
.PARAMETER LimitingCollectionId
    ID of the limiting device collection, for example SMS00001. Required unless -LimitingCollectionName is given.
.PARAMETER NamePattern
    Wildcard on the application name. Default: * (every application with the status UPGRADE NEEDED).
.PARAMETER ApplicationName
    Exact application names to create collections for. Default: every application with the status UPGRADE NEEDED.
.PARAMETER Force
    Does not ask before each collection. For a caller that has asked already (Start-AppVersionUpgrade.ps1).
.PARAMETER OutputPath
    Folder for the result files. Default: the folder of the report file.
.PARAMETER PassThru
    Returns the result rows to the pipeline.
.EXAMPLE
    .\New-AppVersionCollections.ps1 -SiteCode 'PS1' -SMSProvider 'sccm01.contoso.com' `
        -ReportPath C:\Reports\AppDeploymentVersionReport-PS1-20261208-101500.json -LimitingCollectionName 'All Workstations'
.NOTES
    Needs the ConfigMgr console (the ConfigurationManager module) and the right to create device collections, for example
    the Collection Manager role. -WhatIf shows what would be created. The cmdlets are the ones that collection-manager uses:
    New-CMDeviceCollection, Add-CMDeviceCollectionQueryMembershipRule, Invoke-CMCollectionUpdate.
#>
[CmdletBinding(SupportsShouldProcess, DefaultParameterSetName = 'ByName')]
param(
    [Parameter(Mandatory)][ValidatePattern('\A[A-Za-z0-9]{3}\z')][string]$SiteCode,
    [Parameter(Mandatory)][string]$SMSProvider,
    [Parameter(Mandatory)][string]$ReportPath,
    [Parameter(Mandatory, ParameterSetName = 'ByName')][ValidateNotNullOrEmpty()][string]$LimitingCollectionName,
    [Parameter(Mandatory, ParameterSetName = 'ById')][ValidatePattern('\A[A-Za-z0-9]{8}\z')][string]$LimitingCollectionId,
    [string]$NamePattern = '*',
    [string[]]$ApplicationName,
    [switch]$Force,
    [string]$OutputPath,
    [switch]$PassThru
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


function Read-CreateChoice {
    # Yes / No / Yes to All / Cancel. Returns 'Yes', 'No', 'All' or 'Cancel'.
    param([Parameter(Mandatory)][string]$Title, [Parameter(Mandatory)][string]$Question)
    $choices = [System.Management.Automation.Host.ChoiceDescription[]]@(
        (New-Object System.Management.Automation.Host.ChoiceDescription '&Yes', 'Do this one.'),
        (New-Object System.Management.Automation.Host.ChoiceDescription '&No', 'Skip this one.'),
        (New-Object System.Management.Automation.Host.ChoiceDescription 'Yes to &All', 'Do this one and every remaining one without asking.'),
        (New-Object System.Management.Automation.Host.ChoiceDescription '&Cancel', 'Stop. What is already done stays.'))
    try { $answer = $Host.UI.PromptForChoice($Title, $Question, $choices, 0) }
    catch { throw "The script cannot ask for a confirmation here, so it changes nothing more. $($_.Exception.Message)" }
    return @('Yes', 'No', 'All', 'Cancel')[$answer]
}

function ConvertTo-WqlText {
    param([string]$Text)
    return (($Text -replace '\\', '\\\\') -replace "'", "''")
}

function Read-JsonRows {
    # A JSON file with one object or an array of objects. Always returns an array.
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "The file '$Path' does not exist." }
    $parsed = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json
    return , @($parsed | Where-Object { $null -ne $_ })
}

$originalLocation = Get-Location
Enter-CMSiteDrive -SiteCode $SiteCode -Server $SMSProvider

try {
    $rows = Read-JsonRows -Path $ReportPath
    if ($rows.Count -gt 0) {
        foreach ($need in 'Application', 'DeployedVersion', 'Status', 'CollectionQueries') {
            if (-not $rows[0].PSObject.Properties[$need]) { throw "The report file has no '$need' column. Use the JSON file of Get-AppDeploymentVersionReport.ps1." }
        }
    }

    # The limiting collection must be one device collection.
    if ($LimitingCollectionId) { $limitFilter = "CollectionID = '{0}'" -f (ConvertTo-WqlText $LimitingCollectionId.ToUpperInvariant()) }
    else { $limitFilter = "Name = '{0}'" -f (ConvertTo-WqlText $LimitingCollectionName) }
    $limit = @(Invoke-CMWmiQuery -Query "SELECT CollectionID, Name, CollectionType FROM SMS_Collection WHERE CollectionType = 2 AND $limitFilter" -ErrorAction Stop)
    if ($limit.Count -ne 1) {
        throw ("The limiting collection must match exactly one device collection on {0}; {1} matched ({2}). Nothing was created." -f $SMSProvider, $limit.Count, $(if ($LimitingCollectionId) { $LimitingCollectionId } else { $LimitingCollectionName }))
    }
    $limitId = [string]$limit[0].CollectionID
    $limitName = [string]$limit[0].Name
    # New-CMDeviceCollection takes the limiting collection by name (the form that collection-manager uses), so the name must be unique.
    $sameName = @(Invoke-CMWmiQuery -Query ("SELECT CollectionID FROM SMS_Collection WHERE CollectionType = 2 AND Name = '{0}'" -f (ConvertTo-WqlText $limitName)) -ErrorAction Stop)
    if ($sameName.Count -ne 1) { throw "More than one device collection is named '$limitName'. Nothing was created. Rename one of them." }
    Write-Host ("Limiting collection: {0} ({1})" -f $limitName, $limitId) -ForegroundColor Cyan

    $targets = @($rows | Where-Object { $_.Status -eq 'UPGRADE NEEDED' -and @($_.CollectionQueries).Count -gt 0 -and $_.Application -like $NamePattern -and (-not $ApplicationName -or $ApplicationName -contains $_.Application) })
    Write-Host ("{0} application(s) in the report need a collection." -f $targets.Count)

    $yesToAll = $false
    $cancelled = $false
    $index = 0
    $results = New-Object System.Collections.Generic.List[object]

    foreach ($t in $targets) {
        $index++
        $queries = @($t.CollectionQueries | ForEach-Object { [string]$_ })
        $collName = '{0} - LT {1}' -f $t.Application, $t.DeployedVersion
        $row = [pscustomobject][ordered]@{
            SiteCode = $SiteCode; Application = [string]$t.Application; DeployedVersion = [string]$t.DeployedVersion
            LowestInstalledVersion = [string]$t.LowestInstalledVersion; InstallsBelowDeployed = [int]$t.InstallsBelowDeployed
            CI_ID = $t.CI_ID; CollectionName = $collName; CollectionID = ''; LimitingCollection = "$limitName ($limitId)"
            Updates = 'Full update every 7 days; incremental updates off'; Queries = $queries; Outcome = ''
        }
        $results.Add($row)

        if ($cancelled) { $row.Outcome = 'Cancelled'; continue }
        if ($collName.Length -gt 255) { $row.Outcome = 'Failed: the name is longer than 255 characters'; Write-Warning $row.Outcome; continue }

        $same = @(Invoke-CMWmiQuery -Query ("SELECT CollectionID, Name FROM SMS_Collection WHERE CollectionType = 2 AND Name = '{0}'" -f (ConvertTo-WqlText $collName)) -ErrorAction Stop)
        if ($same.Count -gt 0) {
            $row.CollectionID = [string]$same[0].CollectionID
            $row.Outcome = 'Exists'
            Write-Host ("[SKIP] {0} -- exists as {1}; it is not changed" -f $collName, $row.CollectionID) -ForegroundColor DarkGray
            continue
        }

        # A rule with a query that does not work gives an empty collection without an error, so the site runs it first.
        $bad = $null
        foreach ($q in $queries) {
            try { [void](@(Invoke-CMWmiQuery -Query $q -Option Lazy -ErrorAction Stop)) }
            catch { $bad = $_.Exception.Message; break }
        }
        if ($bad) { $row.Outcome = "Failed: the site rejected the query. $bad"; Write-Host ("[FAIL] {0} -- {1}" -f $collName, $row.Outcome) -ForegroundColor Red; continue }

        if (-not $Force -and -not $yesToAll -and -not $WhatIfPreference) {
            Write-Host ''
            Write-Host ("Collection : {0}" -f $collName) -ForegroundColor Yellow
            Write-Host ("Limited to : {0} ({1})" -f $limitName, $limitId)
            Write-Host ("Updates    : {0}" -f $row.Updates)
            Write-Host ("Installs below {0}: {1} (lowest installed {2})" -f $t.DeployedVersion, $t.InstallsBelowDeployed, $t.LowestInstalledVersion)
            foreach ($q in $queries) { Write-Host ("Query      : {0}" -f $q) }
            switch (Read-CreateChoice -Title "Create on $SMSProvider" -Question "Create the collection '$collName'?") {
                'No' { $row.Outcome = 'Declined'; continue }
                'Cancel' { $cancelled = $true; $row.Outcome = 'Cancelled'; continue }
                'All' { $yesToAll = $true }
            }
            if ($row.Outcome) { continue }
        }

        if (-not $PSCmdlet.ShouldProcess($collName, "Create device collection limited to '$limitName' on $SMSProvider")) { $row.Outcome = 'WhatIf'; continue }

        $newId = ''
        try {
            $comment = 'Devices with {0} below {1} (lowest installed {2}). Created {3} by New-AppVersionCollections.' -f $t.Application, $t.DeployedVersion, $t.LowestInstalledVersion, (Get-Date -Format 'yyyy-MM-dd')
            # RefreshType 2 is periodic only: no incremental updates (4 is continuous, 6 is both).
            $schedule = New-CMSchedule -RecurInterval Days -RecurCount 7
            $collection = New-CMDeviceCollection -Name $collName -LimitingCollectionName $limitName -RefreshType 2 -RefreshSchedule $schedule -Comment $comment -ErrorAction Stop
            $newId = [string]$collection.CollectionID
            if (-not $newId) { throw 'The site returned no collection ID.' }
            $row.CollectionID = $newId

            foreach ($q in $queries) {
                $ruleName = if ($q -match 'ADD_REMOVE_PROGRAMS_64') { 'Below version (ARP64)' } else { 'Below version (ARP)' }
                Add-CMDeviceCollectionQueryMembershipRule -CollectionId $newId -RuleName $ruleName -QueryExpression $q -ErrorAction Stop
            }
            Invoke-CMCollectionUpdate -CollectionId $newId -ErrorAction Stop

            # Read it back: the report shows what the site holds, not what this script sent.
            $back = @(Invoke-CMWmiQuery -Query ("SELECT CollectionID, RefreshType FROM SMS_Collection WHERE CollectionID = '{0}'" -f (ConvertTo-WqlText $newId)) -ErrorAction Stop) | Select-Object -First 1
            $ruleCount = @(Get-CMDeviceCollectionQueryMembershipRule -CollectionId $newId -ErrorAction SilentlyContinue).Count
            $notes = @()
            if ($back -and [int]$back.RefreshType -ne 2) { $notes += "RefreshType is $($back.RefreshType), expected 2" }
            if ($ruleCount -ne $queries.Count) { $notes += "$ruleCount query rule(s) found, expected $($queries.Count)" }
            $row.Outcome = if ($notes.Count -gt 0) { 'Created, check: ' + ($notes -join '; ') } else { 'Created' }
            Write-Host ("[NEW]  {0} -> {1}" -f $collName, $newId) -ForegroundColor Green
        }
        catch {
            $why = $_.Exception.Message
            $row.Outcome = "Failed: $why"
            Write-Host ("[FAIL] {0} -- {1}" -f $collName, $why) -ForegroundColor Red
            if ($newId) {
                # Only the collection that this run just made is removed, so a half-built collection is not left behind.
                try { Remove-CMDeviceCollection -CollectionId $newId -Force -ErrorAction Stop; $row.Outcome += " (the half-built collection $newId was removed)"; $row.CollectionID = '' }
                catch { $row.Outcome += " (the half-built collection $newId could not be removed: $($_.Exception.Message))" }
            }
        }
    }

    # ---- what was done
    $made = @($results | Where-Object { $_.Outcome -like 'Created*' })
    Write-Host ''
    Write-Host '---------------------------------------------------------------' -ForegroundColor Cyan
    Write-Host ("Collections created: {0}   Not created: {1}" -f $made.Count, ($results.Count - $made.Count)) -ForegroundColor Cyan
    foreach ($c in $made) {
        Write-Host ''
        Write-Host ("Name          : {0}" -f $c.CollectionName)
        Write-Host ("Collection ID : {0}" -f $c.CollectionID)
        Write-Host ("Limited to    : {0}" -f $c.LimitingCollection)
        Write-Host ("Updates       : {0}" -f $c.Updates)
        foreach ($q in $c.Queries) { Write-Host ("Query         : {0}" -f $q) }
        if ($c.Outcome -ne 'Created') { Write-Host ("Check         : {0}" -f $c.Outcome) -ForegroundColor Yellow }
    }
    foreach ($c in @($results | Where-Object { $_.Outcome -notlike 'Created*' })) {
        Write-Host ("{0} : {1}{2}" -f $c.CollectionName, $c.Outcome, $(if ($c.CollectionID) { " ($($c.CollectionID))" } else { '' })) -ForegroundColor Yellow
    }

    if ($results.Count -gt 0 -and -not $WhatIfPreference) {
        $folder = if ($OutputPath) { $OutputPath } else { Split-Path -Parent (Resolve-Path -LiteralPath $ReportPath).Path }
        if (-not (Test-Path -LiteralPath $folder)) { New-Item -ItemType Directory -Path $folder -Force | Out-Null }
        $base = Join-Path $folder ("AppVersionCollections-{0}-{1}" -f $SiteCode, (Get-Date -Format 'yyyyMMdd-HHmmss'))
        # The folder is the one of the report file or the one that you named: it is written even when nothing was created.
        ConvertTo-Json -InputObject @($results) -Depth 5 | Set-Content -LiteralPath "$base.json" -Encoding UTF8
        $results | Select-Object SiteCode, Application, DeployedVersion, LowestInstalledVersion, InstallsBelowDeployed, CollectionName, CollectionID, LimitingCollection, Updates, Outcome,
        @{ n = 'Queries'; e = { $_.Queries -join ' | ' } } | Export-Csv -LiteralPath "$base.csv" -NoTypeInformation -Encoding UTF8
        Write-Host ''
        Write-Host "Wrote $base.json and $base.csv. Part 3: New-AppVersionDeployments.ps1 -CollectionsPath '$base.json'" -ForegroundColor Green
    }
    if ($PassThru) { $results }
}
finally {
    Exit-CMSiteDrive -Location $originalLocation
}
