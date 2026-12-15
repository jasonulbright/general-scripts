<#
.SYNOPSIS
    Part 3 of 3. Deploys each application to the "<Application> - LT <DisplayVersion>" collection that part 2 made.
.DESCRIPTION
    Reads the JSON file of New-AppVersionCollections.ps1 and, for every collection that part 2 created, creates an
    application deployment of that application (Install action) to that collection.

    Defaults: Required install; available now; deadline 7 days from now (-DeadlineDelayDays); local time; user
    notification "DisplayAll"; the deployment follows maintenance windows (-OverrideServiceWindow and
    -RebootOutsideServiceWindow turn that off). With -DeployPurpose Available there is no deadline.

    Before each deployment the script checks that the application exists once, that the application version is still the
    one in the report, that the collection exists, and that the collection has no deployment of the application yet. A
    deployment that exists is never changed. The script asks before each deployment: Yes, No, Yes to All, Cancel. At the
    end it lists the application, version, collection name and ID, purpose, times and deployment ID of every deployment
    it created, and writes them to a JSON and a CSV file.

    Content: the script does not check where the content is. Use -DistributionPointGroupName to distribute the content
    of each application to a distribution point group, or distribute it before you run this script. A client that has
    no content for a required deployment cannot install.
.PARAMETER SiteCode
    3-character site code. Must be the site code that part 2 wrote.
.PARAMETER SMSProvider
    SMS Provider server host name.
.PARAMETER CollectionsPath
    The JSON file of New-AppVersionCollections.ps1.
.PARAMETER DeployPurpose
    Required (default) or Available.
.PARAMETER DeadlineDelayDays
    Days from now to the deadline of a required deployment. Default 7. 0 is a deadline as soon as the policy arrives.
.PARAMETER UserNotification
    DisplayAll (default), DisplaySoftwareCenterOnly or HideAll.
.PARAMETER OverrideServiceWindow
    Install outside a maintenance window after the deadline.
.PARAMETER RebootOutsideServiceWindow
    Restart outside a maintenance window after the deadline.
.PARAMETER DistributionPointGroupName
    Distribute the content of the application to this distribution point group when the deployment is created.
.PARAMETER IncludeExistingCollections
    Also deploy to a collection that part 2 found with the same name (Outcome "Exists"). Part 2 never changed those.
.PARAMETER NamePattern
    Wildcard on the application name. Default: * (every collection that part 2 created).
.PARAMETER ApplicationName
    Exact application names to deploy. Default: every application of the file.
.PARAMETER Force
    Does not ask before each deployment. For a caller that has asked already (Start-AppVersionUpgrade.ps1).
.PARAMETER OutputPath
    Folder for the result files. Default: the folder of the collections file.
.PARAMETER PassThru
    Returns the result rows to the pipeline.
.EXAMPLE
    .\New-AppVersionDeployments.ps1 -SiteCode 'PS1' -SMSProvider 'sccm01.contoso.com' `
        -CollectionsPath C:\Reports\AppVersionCollections-PS1-20261208-102000.json
.EXAMPLE
    # Available now, no deadline, content to a distribution point group:
    .\New-AppVersionDeployments.ps1 -SiteCode 'PS1' -SMSProvider 'sccm01.contoso.com' -CollectionsPath .\AppVersionCollections-PS1.json `
        -DeployPurpose Available -DistributionPointGroupName 'All DPs'
.NOTES
    Needs the ConfigMgr console (the ConfigurationManager module) and the right to create application deployments, for
    example the Application Administrator role. -WhatIf shows what would be created.
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)][ValidatePattern('\A[A-Za-z0-9]{3}\z')][string]$SiteCode,
    [Parameter(Mandatory)][string]$SMSProvider,
    [Parameter(Mandatory)][string]$CollectionsPath,
    [ValidateSet('Required', 'Available')][string]$DeployPurpose = 'Required',
    [ValidateRange(0, 365)][int]$DeadlineDelayDays = 7,
    [ValidateSet('DisplayAll', 'DisplaySoftwareCenterOnly', 'HideAll')][string]$UserNotification = 'DisplayAll',
    [switch]$OverrideServiceWindow,
    [switch]$RebootOutsideServiceWindow,
    [string]$DistributionPointGroupName,
    [switch]$IncludeExistingCollections,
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
    $rows = Read-JsonRows -Path $CollectionsPath
    if ($rows.Count -gt 0) {
        foreach ($need in 'Application', 'DeployedVersion', 'CollectionName', 'CollectionID', 'Outcome') {
            if (-not $rows[0].PSObject.Properties[$need]) { throw "The collections file has no '$need' column. Use the JSON file of New-AppVersionCollections.ps1." }
        }
        if ($rows[0].PSObject.Properties['SiteCode'] -and [string]$rows[0].SiteCode -and [string]$rows[0].SiteCode -ne $SiteCode) {
            throw "The collections file is from site $($rows[0].SiteCode), but -SiteCode is $SiteCode. Nothing was deployed."
        }
    }

    $eligible = @($rows | Where-Object {
            $_.CollectionID -and $_.Application -like $NamePattern -and (-not $ApplicationName -or $ApplicationName -contains $_.Application) -and
            ($_.Outcome -like 'Created*' -or ($IncludeExistingCollections -and $_.Outcome -eq 'Exists'))
        })
    Write-Host ("{0} collection(s) in the file are ready for a deployment." -f $eligible.Count)

    $now = Get-Date
    $deadline = $now.AddDays($DeadlineDelayDays)
    $yesToAll = $false
    $cancelled = $false
    $results = New-Object System.Collections.Generic.List[object]

    foreach ($t in $eligible) {
        $appName = [string]$t.Application
        $collId = [string]$t.CollectionID
        $row = [pscustomobject][ordered]@{
            SiteCode = $SiteCode; Application = $appName; DeployedVersion = [string]$t.DeployedVersion
            CollectionName = [string]$t.CollectionName; CollectionID = $collId; Action = 'Install'; Purpose = $DeployPurpose
            Available = $now.ToString('yyyy-MM-dd HH:mm'); Deadline = $(if ($DeployPurpose -eq 'Required') { $deadline.ToString('yyyy-MM-dd HH:mm') } else { '' })
            UserNotification = $UserNotification; DeploymentID = ''; Outcome = ''
        }
        $results.Add($row)
        if ($cancelled) { $row.Outcome = 'Cancelled'; continue }

        # ---- checks before anything is created
        $app = @(Get-CMApplication -Name $appName -DisableWildcardHandling -ErrorAction SilentlyContinue)
        if ($app.Count -ne 1) { $row.Outcome = "Skipped: $($app.Count) application(s) named '$appName'"; Write-Host ("[SKIP] {0} -- {1}" -f $appName, $row.Outcome) -ForegroundColor Yellow; continue }
        if ($t.PSObject.Properties['DeployedVersion'] -and [string]$app[0].SoftwareVersion -and [string]$app[0].SoftwareVersion -ne [string]$t.DeployedVersion) {
            $row.Outcome = "Skipped: the application version is now $($app[0].SoftwareVersion), not $($t.DeployedVersion). Run the report again"
            Write-Host ("[SKIP] {0} -- {1}" -f $appName, $row.Outcome) -ForegroundColor Yellow; continue
        }
        $coll = @(Get-CMDeviceCollection -CollectionId $collId -ErrorAction SilentlyContinue)
        if ($coll.Count -ne 1) { $row.Outcome = "Skipped: collection $collId not found"; Write-Host ("[SKIP] {0} -- {1}" -f $appName, $row.Outcome) -ForegroundColor Yellow; continue }
        $row.CollectionName = [string]$coll[0].Name
        $have = @(Get-CMApplicationDeployment -Name $appName -DisableWildcardHandling -ErrorAction SilentlyContinue | Where-Object { [string]$_.CollectionID -eq $collId })
        if ($have.Count -gt 0) {
            $row.DeploymentID = [string]$have[0].DeploymentID
            $row.Outcome = 'Exists'
            Write-Host ("[SKIP] {0} -> {1} -- a deployment exists; it is not changed" -f $appName, $row.CollectionName) -ForegroundColor DarkGray
            continue
        }

        if (-not $Force -and -not $yesToAll -and -not $WhatIfPreference) {
            Write-Host ''
            Write-Host ("Application : {0}  (version {1})" -f $appName, $t.DeployedVersion) -ForegroundColor Yellow
            Write-Host ("Collection  : {0} ({1})" -f $row.CollectionName, $collId)
            Write-Host ("Deployment  : {0} Install; available {1}{2}; notification {3}; {4}" -f $DeployPurpose, $row.Available, $(if ($row.Deadline) { "; deadline $($row.Deadline)" } else { '' }), $UserNotification, $(if ($OverrideServiceWindow) { 'ignores maintenance windows' } else { 'follows maintenance windows' }))
            if ($DistributionPointGroupName) { Write-Host ("Content     : distributed to '{0}'" -f $DistributionPointGroupName) }
            if ($t.PSObject.Properties['InstallsBelowDeployed']) { Write-Host ("Installs below {0}: {1}" -f $t.DeployedVersion, $t.InstallsBelowDeployed) }
            switch (Read-CreateChoice -Title "Deploy on $SMSProvider" -Question "Deploy '$appName' to '$($row.CollectionName)'?") {
                'No' { $row.Outcome = 'Declined'; continue }
                'Cancel' { $cancelled = $true; $row.Outcome = 'Cancelled'; continue }
                'All' { $yesToAll = $true }
            }
            if ($row.Outcome) { continue }
        }

        if (-not $PSCmdlet.ShouldProcess("$appName -> $($row.CollectionName)", "Create $DeployPurpose install deployment on $SMSProvider")) { $row.Outcome = 'WhatIf'; continue }

        try {
            $splat = @{
                Name                       = $appName
                CollectionId               = $collId
                DeployAction               = 'Install'
                DeployPurpose              = $DeployPurpose
                AvailableDateTime          = $now
                TimeBaseOn                 = 'LocalTime'
                UserNotification           = $UserNotification
                OverrideServiceWindow      = [bool]$OverrideServiceWindow
                RebootOutsideServiceWindow = [bool]$RebootOutsideServiceWindow
                Comment                    = ('Upgrade to {0}: devices below that version. Created {1} by New-AppVersionDeployments.' -f $t.DeployedVersion, (Get-Date -Format 'yyyy-MM-dd'))
                ErrorAction                = 'Stop'
            }
            if ($DeployPurpose -eq 'Required') { $splat['DeadlineDateTime'] = $deadline }
            if ($DistributionPointGroupName) { $splat['DistributeContent'] = $true; $splat['DistributionPointGroupName'] = $DistributionPointGroupName }
            New-CMApplicationDeployment @splat | Out-Null

            # Read it back for the deployment ID.
            $made = @(Get-CMApplicationDeployment -Name $appName -DisableWildcardHandling -ErrorAction SilentlyContinue | Where-Object { [string]$_.CollectionID -eq $collId })
            if ($made.Count -gt 0) { $row.DeploymentID = [string]$made[0].DeploymentID; $row.Outcome = 'Created' }
            else { $row.Outcome = 'Created, check: the deployment was not found when it was read back' }
            Write-Host ("[NEW]  {0} -> {1} ({2}) {3}" -f $appName, $row.CollectionName, $collId, $row.DeploymentID) -ForegroundColor Green
        }
        catch {
            if ($_.Exception.Message -match 'already (exists|deployed|been deployed)') {
                $row.Outcome = 'Exists'
                Write-Host ("[SKIP] {0} -> {1} -- already deployed (treated as success)" -f $appName, $row.CollectionName) -ForegroundColor DarkGray
            }
            else {
                $row.Outcome = "Failed: $($_.Exception.Message)"
                Write-Host ("[FAIL] {0} -> {1} -- {2}" -f $appName, $row.CollectionName, $_.Exception.Message) -ForegroundColor Red
            }
        }
    }

    # ---- what was done
    $made = @($results | Where-Object { $_.Outcome -like 'Created*' })
    Write-Host ''
    Write-Host '---------------------------------------------------------------' -ForegroundColor Cyan
    Write-Host ("Deployments created: {0}   Not created: {1}" -f $made.Count, ($results.Count - $made.Count)) -ForegroundColor Cyan
    foreach ($d in $made) {
        Write-Host ''
        Write-Host ("Application   : {0}  (version {1})" -f $d.Application, $d.DeployedVersion)
        Write-Host ("Collection    : {0} ({1})" -f $d.CollectionName, $d.CollectionID)
        Write-Host ("Deployment    : {0} {1}; available {2}{3}; notification {4}" -f $d.Purpose, $d.Action, $d.Available, $(if ($d.Deadline) { "; deadline $($d.Deadline)" } else { '' }), $d.UserNotification)
        Write-Host ("Deployment ID : {0}" -f $(if ($d.DeploymentID) { $d.DeploymentID } else { '-' }))
        if ($d.Outcome -ne 'Created') { Write-Host ("Check         : {0}" -f $d.Outcome) -ForegroundColor Yellow }
    }
    foreach ($d in @($results | Where-Object { $_.Outcome -notlike 'Created*' })) {
        Write-Host ("{0} -> {1} : {2}" -f $d.Application, $d.CollectionName, $d.Outcome) -ForegroundColor Yellow
    }
    Write-Host 'Check that the content of each application is on a distribution point that the clients can reach.'

    if ($results.Count -gt 0 -and -not $WhatIfPreference) {
        $folder = if ($OutputPath) { $OutputPath } else { Split-Path -Parent (Resolve-Path -LiteralPath $CollectionsPath).Path }
        if (-not (Test-Path -LiteralPath $folder)) { New-Item -ItemType Directory -Path $folder -Force | Out-Null }
        $base = Join-Path $folder ("AppVersionDeployments-{0}-{1}" -f $SiteCode, (Get-Date -Format 'yyyyMMdd-HHmmss'))
        ConvertTo-Json -InputObject @($results) -Depth 4 | Set-Content -LiteralPath "$base.json" -Encoding UTF8
        $results | Export-Csv -LiteralPath "$base.csv" -NoTypeInformation -Encoding UTF8
        Write-Host "Wrote $base.json and $base.csv" -ForegroundColor Green
    }
    if ($PassThru) { $results }
}
finally {
    Exit-CMSiteDrive -Location $originalLocation
}
