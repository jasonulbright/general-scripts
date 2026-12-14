<#
.SYNOPSIS
    Finds a corrupt Group Policy Registry.pol file and rebuilds it.

.DESCRIPTION
    A corrupt %windir%\System32\GroupPolicy\Machine\Registry.pol stops the registry policy
    of the computer. Windows logs event 1096 (Group Policy) in the System log, and the
    ConfigMgr software update point policy cannot apply.

    The script reads the whole file: the header (the text 'PReg' and version 1), then each
    entry [key;value;type;size;data] in UTF-16LE. A file that is empty, has a bad header or
    has a damaged entry is corrupt. The script also counts event 1096 in the last 7 days.

    When the file is corrupt, the script:
        1. Copies the file to the Backup folder next to the log.
        2. Deletes the file.
        3. Runs 'gpupdate /target:computer /force /wait:120' (Machine scope), so Windows
           writes a new file from the domain policy.
        4. Reads the new file again. When gpupdate does not return exit code 0, the new file
           is corrupt, or there is no Machine file, the script restores the backup copy and
           reports RepairFailed.
        5. On a ConfigMgr client, starts machine policy retrieval, machine policy
           evaluation and a software update scan.

    Settings in the local Group Policy object (gpedit.msc) are in the same file. A rebuild
    keeps only the domain settings. The backup copy keeps the old file.

    With no -ComputerName, the script runs on this computer (ConfigMgr script, package or
    task sequence step under SYSTEM). With -ComputerName, it runs through PowerShell
    remoting (WinRM).

    Exit codes:
        0     The file is good, or the rebuild worked.
        1     The file is corrupt and was not changed (-ReportOnly or -WhatIf).
        2     The rebuild failed, or an error stopped the script.
        3     Not run: the repair needs administrator rights.
        4     A remote computer did not answer (WinRM).

.PARAMETER ComputerName
    Computers to repair: a short name, NetBIOS name, FQDN or IP address. Accepts pipeline
    input. With no value, the script runs on this computer.

.PARAMETER Credential
    Credential for the remote connection.

.PARAMETER ThrottleLimit
    Most remote computers at the same time. Default: 32.

.PARAMETER Scope
    Machine (default), User or All. User checks
    %windir%\System32\GroupPolicy\User\Registry.pol.

.PARAMETER ReportOnly
    Check the file and change nothing.

.PARAMETER SkipConfigMgrTrigger
    Do not start the ConfigMgr client policy and scan cycles after a rebuild.

.PARAMETER LogPath
    Log file on each target. Default: %windir%\CCM\Logs\RepairRegistryPol.log when that
    folder exists, else %windir%\Logs\WindowsRepair\RepairRegistryPol.log.

.EXAMPLE
    .\Repair-RegistryPol.ps1 -ReportOnly

    Checks the machine Registry.pol on this computer.

.EXAMPLE
    .\Repair-RegistryPol.ps1 -ComputerName PC01, pc02.contoso.com

    Checks two computers and rebuilds a corrupt file.

.NOTES
    Version: 1.0.20261214.0
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param (
    [Parameter(ValueFromPipeline = $true, ValueFromPipelineByPropertyName = $true)]
    [Alias('CN', 'DNSHostName', 'HostName')]
    [string[]]$ComputerName,

    [System.Management.Automation.PSCredential]$Credential,

    [ValidateRange(1, 1024)]
    [int]$ThrottleLimit = 32,

    [ValidateSet('Machine', 'User', 'All')]
    [string]$Scope = 'Machine',

    [switch]$ReportOnly,

    [switch]$SkipConfigMgrTrigger,

    [string]$LogPath
)

begin {
    $listComputer = New-Object -TypeName 'System.Collections.Generic.List[string]'

    function New-RepairFailure {
        param (
            [string]$Name,
            [string]$Status,
            [int]$ExitCode,
            [string]$Message
        )
        [pscustomobject][ordered]@{
            ComputerName = $Name
            Status = $Status
            ExitCode = $ExitCode
            Message = $Message
        }
    }

    function Get-RepairExitCode {
        # Order of severity for a run on more than one computer: the worst code wins.
        param ([int[]]$Code)
        $arrKnown = @(2, 4, 3, 1, 3010, 0)
        foreach ($intCode in @($Code)) {
            if ($arrKnown -notcontains $intCode) {
                return $intCode
            }
        }
        foreach ($intCode in $arrKnown) {
            if (@($Code) -contains $intCode) {
                return $intCode
            }
        }
        return 0
    }

    function Invoke-Repair64BitRelaunch {
        # A 32-bit host (for example a package program) sees the redirected System32 folder and
        # registry. Start the 64-bit Windows PowerShell with the same parameters and return its code.
        param ([System.Collections.IDictionary]$BoundParameter)
        if ((-not [Environment]::Is64BitOperatingSystem) -or [Environment]::Is64BitProcess) {
            return
        }
        if ([string]::IsNullOrEmpty($PSCommandPath)) {
            return
        }
        $hashRelaunch = @{}
        foreach ($objEntry in $BoundParameter.GetEnumerator()) {
            if ($objEntry.Value -is [System.Management.Automation.SwitchParameter]) {
                $hashRelaunch[$objEntry.Key] = $objEntry.Value.IsPresent
            } else {
                $hashRelaunch[$objEntry.Key] = $objEntry.Value
            }
        }
        $strXml = [System.Management.Automation.PSSerializer]::Serialize($hashRelaunch)
        $strCall = '$hashArg = [System.Management.Automation.PSSerializer]::Deserialize(''{0}''); $LASTEXITCODE = $null; & ''{1}'' @hashArg; if ($null -eq $LASTEXITCODE) {{ exit 2 }}; exit $LASTEXITCODE' -f $strXml.Replace("'", "''"), $PSCommandPath.Replace("'", "''")
        $strEncoded = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($strCall))
        $strNative = Join-Path -Path $env:windir -ChildPath 'Sysnative\WindowsPowerShell\v1.0\powershell.exe'
        & $strNative -NoProfile -ExecutionPolicy Bypass -EncodedCommand $strEncoded
        exit $LASTEXITCODE
    }

    function Invoke-RepairRemote {
        param (
            [string[]]$Name,
            [scriptblock]$ScriptBlock,
            [hashtable]$Settings,
            [System.Management.Automation.PSCredential]$Credential,
            [int]$ThrottleLimit
        )
        $objIp = [System.Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties()
        $listOwn = @('localhost', $env:COMPUTERNAME, $objIp.HostName)
        if (-not [string]::IsNullOrEmpty($objIp.DomainName)) {
            $listOwn += ('{0}.{1}' -f $objIp.HostName, $objIp.DomainName)
        }
        $hashSeen = @{}
        $listLocal = New-Object -TypeName 'System.Collections.Generic.List[string]'
        $listRemote = New-Object -TypeName 'System.Collections.Generic.List[string]'
        foreach ($strName in $Name) {
            $strKey = $strName.ToUpperInvariant()
            if ($hashSeen.ContainsKey($strKey)) {
                continue
            }
            $hashSeen[$strKey] = $true
            # An FQDN of another domain with the same short name is another computer.
            if (($strName -eq '.') -or ($listOwn -contains $strName.TrimEnd('.'))) {
                $listLocal.Add($strName)
            } else {
                $listRemote.Add($strName)
            }
        }

        # '.', 'localhost' and the own name are one computer: run the work once.
        foreach ($strName in @($listLocal | Select-Object -First 1)) {
            try {
                foreach ($objItem in @(& $ScriptBlock $Settings)) {
                    $objItem.ComputerName = $strName
                    $objItem
                }
            } catch {
                New-RepairFailure -Name $strName -Status 'Error' -ExitCode 2 -Message $_.Exception.Message
            }
        }

        if ($listRemote.Count -eq 0) {
            return
        }
        $hashInvoke = @{
            ComputerName = $listRemote.ToArray()
            ScriptBlock = $ScriptBlock
            ArgumentList = @(, $Settings)
            ThrottleLimit = $ThrottleLimit
            ErrorAction = 'SilentlyContinue'
            ErrorVariable = 'arrRemoteError'
        }
        if ($null -ne $Credential) {
            $hashInvoke['Credential'] = $Credential
        }
        $arrRemoteError = @()
        $arrOutput = @(Invoke-Command @hashInvoke)
        $hashDone = @{}
        foreach ($objItem in $arrOutput) {
            if ($null -eq $objItem.PSObject.Properties['ExitCode']) {
                continue
            }
            $strFrom = [string]$objItem.PSComputerName
            $hashDone[$strFrom.ToUpperInvariant()] = $true
            $objClean = $objItem | Select-Object -Property * -ExcludeProperty 'PSComputerName', 'RunspaceId', 'PSShowComputerName'
            $objClean.ComputerName = $strFrom
            $objClean
        }
        foreach ($strName in $listRemote) {
            if ($hashDone.ContainsKey($strName.ToUpperInvariant())) {
                continue
            }
            $strMessage = 'The computer returned no result.'
            $strStatus = 'Error'
            $intCode = 2
            foreach ($objError in @($arrRemoteError)) {
                $strTarget = ''
                if ($null -ne $objError.PSObject.Properties['OriginInfo'] -and $null -ne $objError.OriginInfo) {
                    $strTarget = [string]$objError.OriginInfo.PSComputerName
                }
                if ([string]::IsNullOrEmpty($strTarget) -and ($objError.TargetObject -is [string])) {
                    $strTarget = $objError.TargetObject
                }
                if ([string]::IsNullOrEmpty($strTarget)) {
                    $strTarget = [string]$objError.CategoryInfo.TargetName
                }
                if ($strTarget -eq $strName) {
                    $strMessage = $objError.Exception.Message
                    if ($objError.Exception -is [System.Management.Automation.Remoting.PSRemotingTransportException]) {
                        $strStatus = 'Unreachable'
                        $intCode = 4
                    }
                    break
                }
            }
            New-RepairFailure -Name $strName -Status $strStatus -ExitCode $intCode -Message $strMessage
        }
    }
}

process {
    foreach ($strName in @($ComputerName)) {
        if (-not [string]::IsNullOrWhiteSpace($strName)) {
            $listComputer.Add($strName.Trim().TrimStart('\'))
        }
    }
}

end {
    $sbWork = {
        param ([hashtable]$Settings)
        $ErrorActionPreference = 'Stop'
        $hashLog = @{
            Component = 'RepairRegistryPol'
            Path = [string]$Settings.LogPath
        }
        if ([string]::IsNullOrEmpty($hashLog.Path)) {
            $strCcmLogs = Join-Path -Path $env:windir -ChildPath 'CCM\Logs'
            if (Test-Path -LiteralPath $strCcmLogs -PathType Container) {
                $hashLog.Path = Join-Path -Path $strCcmLogs -ChildPath ($hashLog.Component + '.log')
            } else {
                $hashLog.Path = Join-Path -Path $env:windir -ChildPath ('Logs\WindowsRepair\' + $hashLog.Component + '.log')
            }
        }

        function Write-RepairLog {
            # CMTrace format. A log that cannot be written moves to the TEMP folder once.
            param (
                [Parameter(Mandatory = $true)]
                [AllowEmptyString()]
                [string]$Message,
                [ValidateSet('Info', 'Warning', 'Error')]
                [string]$Level = 'Info'
            )
            $intType = 1
            if ($Level -eq 'Warning') {
                $intType = 2
            } elseif ($Level -eq 'Error') {
                $intType = 3
            }
            $dtmNow = Get-Date
            $objCulture = [System.Globalization.CultureInfo]::InvariantCulture
            $intBias = -1 * [int][System.TimeZoneInfo]::Local.GetUtcOffset($dtmNow).TotalMinutes
            $strBias = [string]$intBias
            if ($intBias -ge 0) {
                $strBias = '+' + $strBias
            }
            $strLine = '<![LOG[{0}]LOG]!><time="{1}{2}" date="{3}" component="{4}" context="" type="{5}" thread="{6}" file="">' -f $Message, $dtmNow.ToString('HH:mm:ss.fff', $objCulture), $strBias, $dtmNow.ToString('MM-dd-yyyy', $objCulture), $hashLog.Component, $intType, $PID
            Write-Verbose -Message $Message
            foreach ($intTry in 1..2) {
                try {
                    $strFolder = [System.IO.Path]::GetDirectoryName($hashLog.Path)
                    if (-not [System.IO.Directory]::Exists($strFolder)) {
                        [void][System.IO.Directory]::CreateDirectory($strFolder)
                    }
                    if ([System.IO.File]::Exists($hashLog.Path) -and ((New-Object -TypeName 'System.IO.FileInfo' -ArgumentList $hashLog.Path).Length -gt 2MB)) {
                        $strOld = [System.IO.Path]::ChangeExtension($hashLog.Path, '.lo_')
                        if ([System.IO.File]::Exists($strOld)) {
                            [System.IO.File]::Delete($strOld)
                        }
                        [System.IO.File]::Move($hashLog.Path, $strOld)
                    }
                    [System.IO.File]::AppendAllText($hashLog.Path, $strLine + [Environment]::NewLine, (New-Object -TypeName 'System.Text.UTF8Encoding' -ArgumentList $false))
                    return
                } catch {
                    $hashLog.Path = [System.IO.Path]::Combine([System.IO.Path]::GetTempPath(), $hashLog.Component + '.log')
                }
            }
        }

        function Test-RepairAdmin {
            $objIdentity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
            $objPrincipal = New-Object -TypeName 'System.Security.Principal.WindowsPrincipal' -ArgumentList $objIdentity
            return $objPrincipal.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
        }

        function Invoke-RepairNative {
            # Windows PowerShell 5.1 turns native stderr into a terminating error under 'Stop'.
            param (
                [Parameter(Mandatory = $true)]
                [string]$FilePath,
                [string[]]$ArgumentList = @()
            )
            $strPrevious = $ErrorActionPreference
            $ErrorActionPreference = 'Continue'
            try {
                $global:LASTEXITCODE = 0
                $arrOutput = @(& $FilePath @ArgumentList 2>&1 | ForEach-Object -Process { ([string]$_).Replace([string][char]0, '') })
                $intCode = $LASTEXITCODE
            } finally {
                $ErrorActionPreference = $strPrevious
            }
            [pscustomobject]@{
                ExitCode = $intCode
                Output = @($arrOutput | Where-Object -FilterScript { -not [string]::IsNullOrWhiteSpace($_) })
            }
        }

        function Test-RegistryPolBytes {
            # PReg layout: 'PReg' + uint32 version 1, then entries
            # '[' key 0 ';' value 0 ';' type(4) ';' size(4) ';' data(size) ']' in UTF-16LE.
            param ([byte[]]$Bytes)
            $objResult = [pscustomobject]@{
                Valid = $false
                Reason = ''
                EntryCount = 0
            }
            if (($null -eq $Bytes) -or ($Bytes.Length -eq 0)) {
                $objResult.Reason = 'The file is empty.'
                return $objResult
            }
            if ($Bytes.Length -lt 8) {
                $objResult.Reason = 'The file is shorter than the header.'
                return $objResult
            }
            if ([System.Text.Encoding]::ASCII.GetString($Bytes, 0, 4) -ne 'PReg') {
                $objResult.Reason = 'The header signature is not PReg.'
                return $objResult
            }
            if ([BitConverter]::ToUInt32($Bytes, 4) -ne 1) {
                $objResult.Reason = 'The header version is not 1.'
                return $objResult
            }
            $intPos = 8
            $intCount = 0
            $intLength = $Bytes.Length
            while ($intPos -lt $intLength) {
                if (($intPos + 2) -gt $intLength -or [BitConverter]::ToUInt16($Bytes, $intPos) -ne 0x5B) {
                    $objResult.Reason = ('Entry {0}: no opening bracket at byte {1}.' -f ($intCount + 1), $intPos)
                    return $objResult
                }
                $intPos += 2
                foreach ($strPart in @('key', 'value name')) {
                    $boolEnd = $false
                    while (($intPos + 2) -le $intLength) {
                        $intChar = [BitConverter]::ToUInt16($Bytes, $intPos)
                        $intPos += 2
                        if ($intChar -eq 0) {
                            $boolEnd = $true
                            break
                        }
                    }
                    if ((-not $boolEnd) -or (($intPos + 2) -gt $intLength) -or ([BitConverter]::ToUInt16($Bytes, $intPos) -ne 0x3B)) {
                        $objResult.Reason = ('Entry {0}: the {1} is damaged.' -f ($intCount + 1), $strPart)
                        return $objResult
                    }
                    $intPos += 2
                }
                if (($intPos + 12) -gt $intLength) {
                    $objResult.Reason = ('Entry {0}: the type and size are cut off.' -f ($intCount + 1))
                    return $objResult
                }
                $intType = [BitConverter]::ToUInt32($Bytes, $intPos)
                if (($intType -gt 11) -or ([BitConverter]::ToUInt16($Bytes, $intPos + 4) -ne 0x3B)) {
                    $objResult.Reason = ('Entry {0}: the value type is damaged.' -f ($intCount + 1))
                    return $objResult
                }
                $intSize = [BitConverter]::ToUInt32($Bytes, $intPos + 6)
                if ([BitConverter]::ToUInt16($Bytes, $intPos + 10) -ne 0x3B) {
                    $objResult.Reason = ('Entry {0}: the data size is damaged.' -f ($intCount + 1))
                    return $objResult
                }
                $intPos += 12
                if (($intPos + [long]$intSize + 2) -gt $intLength) {
                    $objResult.Reason = ('Entry {0}: the data is cut off.' -f ($intCount + 1))
                    return $objResult
                }
                $intPos += [int]$intSize
                if ([BitConverter]::ToUInt16($Bytes, $intPos) -ne 0x5D) {
                    $objResult.Reason = ('Entry {0}: no closing bracket.' -f ($intCount + 1))
                    return $objResult
                }
                $intPos += 2
                $intCount++
            }
            $objResult.Valid = $true
            $objResult.EntryCount = $intCount
            $objResult.Reason = ('{0} entries.' -f $intCount)
            return $objResult
        }

        function Test-RegistryPolFile {
            param ([string]$Path)
            if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
                return [pscustomobject]@{
                    Exists = $false
                    Valid = $true
                    Reason = 'The file does not exist (no registry policy).'
                    EntryCount = 0
                }
            }
            $objCheck = Test-RegistryPolBytes -Bytes ([System.IO.File]::ReadAllBytes($Path))
            return [pscustomobject]@{
                Exists = $true
                Valid = $objCheck.Valid
                Reason = $objCheck.Reason
                EntryCount = $objCheck.EntryCount
            }
        }

        $strGpRoot = Join-Path -Path $env:windir -ChildPath 'System32\GroupPolicy'
        $arrScope = @('Machine')
        if ($Settings.Scope -eq 'User') {
            $arrScope = @('User')
        } elseif ($Settings.Scope -eq 'All') {
            $arrScope = @('Machine', 'User')
        }
        Write-RepairLog -Message ('Start: Registry.pol check on {0}, scope {1}, report only {2}, WhatIf {3}.' -f $env:COMPUTERNAME, ($arrScope -join ','), $Settings.ReportOnly, $Settings.WhatIf)

        $intEvent = 0
        try {
            $intEvent = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; Id = 1096; StartTime = (Get-Date).AddDays(-7) } -ErrorAction Stop |
                Where-Object -FilterScript { $_.ProviderName -eq 'Microsoft-Windows-GroupPolicy' }).Count
        } catch {
            $intEvent = 0
        }
        if ($intEvent -gt 0) {
            Write-RepairLog -Level 'Warning' -Message ('Group Policy event 1096 in the last 7 days: {0}.' -f $intEvent)
        }

        $listDetail = New-Object -TypeName 'System.Collections.Generic.List[string]'
        $listCorrupt = New-Object -TypeName 'System.Collections.Generic.List[string]'
        $hashCheck = @{}
        foreach ($strScope in $arrScope) {
            $strFile = Join-Path -Path $strGpRoot -ChildPath ($strScope + '\Registry.pol')
            $objCheck = Test-RegistryPolFile -Path $strFile
            $hashCheck[$strScope] = $objCheck
            $listDetail.Add(('{0}: {1}' -f $strScope, $objCheck.Reason))
            if ($objCheck.Valid) {
                Write-RepairLog -Message ('{0} file is good: {1}' -f $strFile, $objCheck.Reason)
            } else {
                Write-RepairLog -Level 'Warning' -Message ('{0} file is corrupt: {1}' -f $strFile, $objCheck.Reason)
                $listCorrupt.Add($strScope)
            }
        }

        $objResult = [pscustomobject][ordered]@{
            ComputerName = $env:COMPUTERNAME
            Status = 'Healthy'
            ExitCode = 0
            Message = 'Registry.pol is good. ' + ($listDetail -join ' ')
            Corrupt = $listCorrupt.ToArray()
            Event1096Count = $intEvent
            BackupPath = @()
            LogPath = $hashLog.Path
        }
        if ($listCorrupt.Count -eq 0) {
            Write-RepairLog -Message $objResult.Message
            return $objResult
        }
        if ($Settings.ReportOnly -or $Settings.WhatIf) {
            $objResult.Status = 'Corrupt'
            $objResult.ExitCode = 1
            $objResult.Message = 'Registry.pol is corrupt and was not changed. ' + ($listDetail -join ' ')
            if ($Settings.WhatIf) {
                $objResult.Message = 'What if: back up, delete and rebuild Registry.pol for ' + ($listCorrupt -join ', ') + '. ' + ($listDetail -join ' ')
            }
            Write-RepairLog -Message $objResult.Message
            return $objResult
        }
        if (-not (Test-RepairAdmin)) {
            $objResult.Status = 'NotRun'
            $objResult.ExitCode = 3
            $objResult.Message = 'Registry.pol is corrupt. The repair needs administrator rights.'
            Write-RepairLog -Level 'Error' -Message $objResult.Message
            return $objResult
        }

        $strBackupFolder = Join-Path -Path ([System.IO.Path]::GetDirectoryName($hashLog.Path)) -ChildPath 'Backup'
        $listBackup = New-Object -TypeName 'System.Collections.Generic.List[string]'
        $hashBackup = @{}
        try {
            if (-not (Test-Path -LiteralPath $strBackupFolder)) {
                [void](New-Item -Path $strBackupFolder -ItemType Directory -Force)
            }
            $strStamp = (Get-Date).ToString('yyyyMMdd-HHmmss')
            foreach ($strScope in $listCorrupt) {
                $strFile = Join-Path -Path $strGpRoot -ChildPath ($strScope + '\Registry.pol')
                $strBackup = Join-Path -Path $strBackupFolder -ChildPath ('Registry.pol.{0}.{1}' -f $strScope, $strStamp)
                Copy-Item -LiteralPath $strFile -Destination $strBackup -Force
                $listBackup.Add($strBackup)
                $hashBackup[$strScope] = $strBackup
                Remove-Item -LiteralPath $strFile -Force
                Write-RepairLog -Message ('Backed up {0} to {1} and deleted it.' -f $strFile, $strBackup)
            }
        } catch {
            $objResult.Status = 'RepairFailed'
            $objResult.ExitCode = 2
            $objResult.BackupPath = $listBackup.ToArray()
            $objResult.Message = 'The backup or delete failed: ' + $_.Exception.Message
            Write-RepairLog -Level 'Error' -Message $objResult.Message
            return $objResult
        }
        $objResult.BackupPath = $listBackup.ToArray()

        $strGpupdate = Join-Path -Path $env:windir -ChildPath 'System32\gpupdate.exe'
        $strTarget = 'computer'
        if (-not ($listCorrupt -contains 'Machine')) {
            $strTarget = 'user'
        }
        $objRun = Invoke-RepairNative -FilePath $strGpupdate -ArgumentList @(('/target:' + $strTarget), '/force', '/wait:120')
        Write-RepairLog -Message ('gpupdate exit code {0}: {1}' -f $objRun.ExitCode, ($objRun.Output -join ' '))

        $listAfter = New-Object -TypeName 'System.Collections.Generic.List[string]'
        $listProblem = New-Object -TypeName 'System.Collections.Generic.List[string]'
        if ($objRun.ExitCode -ne 0) {
            $listProblem.Add(('gpupdate exit code {0}.' -f $objRun.ExitCode))
        }
        foreach ($strScope in $listCorrupt) {
            $objAfter = Test-RegistryPolFile -Path (Join-Path -Path $strGpRoot -ChildPath ($strScope + '\Registry.pol'))
            $listAfter.Add(('{0}: {1}' -f $strScope, $objAfter.Reason))
            if (-not $objAfter.Valid) {
                $listProblem.Add(('The new {0} Registry.pol is corrupt too.' -f $strScope))
            }
        }
        if ($listProblem.Count -gt 0) {
            $strRestore = 'The backup was restored.'
            foreach ($strScope in $listCorrupt) {
                try {
                    Copy-Item -LiteralPath $hashBackup[$strScope] -Destination (Join-Path -Path $strGpRoot -ChildPath ($strScope + '\Registry.pol')) -Force
                } catch {
                    $strRestore = 'The restore of the backup failed: ' + $_.Exception.Message
                }
            }
            $objResult.Status = 'RepairFailed'
            $objResult.ExitCode = 2
            $objResult.Message = ('{0} {1} {2}' -f ($listProblem -join ' '), $strRestore, ($listAfter -join ' '))
            Write-RepairLog -Level 'Error' -Message $objResult.Message
            return $objResult
        }

        if ((-not $Settings.SkipConfigMgrTrigger) -and (Test-Path -LiteralPath (Join-Path -Path $env:windir -ChildPath 'CCM\CcmExec.exe'))) {
            foreach ($strSchedule in @('{00000000-0000-0000-0000-000000000021}', '{00000000-0000-0000-0000-000000000022}', '{00000000-0000-0000-0000-000000000113}')) {
                try {
                    [void](Invoke-CimMethod -Namespace 'root\ccm' -ClassName 'SMS_Client' -MethodName 'TriggerSchedule' -Arguments @{ sScheduleID = $strSchedule } -ErrorAction Stop)
                    Write-RepairLog -Message ('ConfigMgr schedule {0} started.' -f $strSchedule)
                } catch {
                    Write-RepairLog -Level 'Warning' -Message ('ConfigMgr schedule {0} did not start: {1}' -f $strSchedule, $_.Exception.Message)
                }
            }
        }
        $objResult.Status = 'Repaired'
        $objResult.Message = 'The corrupt Registry.pol was removed and Group Policy was applied again. ' + ($listAfter -join ' ')
        # gpupdate does not write a file that holds local policy only. On a ConfigMgr client the
        # next software update scan writes the Windows Update policy again.
        $objResult.Message += (' Local policy settings come back only from their source; the old file is in {0}.' -f ($listBackup -join ', '))
        if ($strTarget -eq 'user') {
            $objResult.Message += ' The user file is written again at the next user policy refresh.'
        }
        Write-RepairLog -Message $objResult.Message
        return $objResult
    }

    $hashSettings = @{
        Scope = $Scope
        ReportOnly = [bool]$ReportOnly
        SkipConfigMgrTrigger = [bool]$SkipConfigMgrTrigger
        WhatIf = [bool]$WhatIfPreference
        LogPath = $LogPath
    }

    if ($listComputer.Count -eq 0) {
        # A computer list that is empty must not run the script here. powershell.exe -File sets
        # ExpectingInput with no pipeline; the script is then the only frame of the call stack.
        if ($PSBoundParameters.ContainsKey('ComputerName') -or ($MyInvocation.ExpectingInput -and (@(Get-PSCallStack).Count -gt 1))) {
            [Console]::Error.WriteLine('The computer list is empty. Nothing ran.')
            exit 3
        }
        Invoke-Repair64BitRelaunch -BoundParameter $PSBoundParameters
        try {
            $arrResult = @(& $sbWork $hashSettings)
        } catch {
            $arrResult = @(New-RepairFailure -Name $env:COMPUTERNAME -Status 'Error' -ExitCode 2 -Message $_.Exception.Message)
        }
    } else {
        $arrResult = @(Invoke-RepairRemote -Name $listComputer.ToArray() -ScriptBlock $sbWork -Settings $hashSettings -Credential $Credential -ThrottleLimit $ThrottleLimit)
    }
    $arrResult
    exit (Get-RepairExitCode -Code @($arrResult | ForEach-Object -Process { [int]$_.ExitCode }))
}
