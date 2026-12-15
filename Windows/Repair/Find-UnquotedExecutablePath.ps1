<#
.SYNOPSIS
    Finds unquoted program paths that contain spaces (CWE-428), and program paths to files
    that do not exist.

.DESCRIPTION
    When a command line starts with a path that has a space and no quotes, for example
    C:\Program Files\Acme App\app.exe -k, Windows tries C:\Program.exe, then
    C:\Program Files\Acme.exe, and only then the intended file. A user who can write one of
    those files gets the rights of the process that runs it. For a service, that is often
    LocalSystem.

    The script reads these places (64-bit and 32-bit registry views, and the hive of each
    signed-in user under HKEY_USERS):
        Service        HKLM\SYSTEM\CurrentControlSet\Services\*\ImagePath
        ScheduledTask  The program of each scheduled task action (report only)
        Uninstall      UninstallString, QuietUninstallString and ModifyPath in the
                       Uninstall keys of HKLM and of each user
        ClassesCommand HKLM\SOFTWARE\Classes and HKU\<SID>_Classes: *\shell\*\command
        Run            Run and RunOnce in HKLM and of each user
        ActiveSetup    Active Setup\Installed Components\*\StubPath

    Each finding has a severity:
        Critical  A file that Windows would run in place of the intended one exists now.
        High      An unquoted path with spaces in a service that runs as LocalSystem.
        Medium    Any other unquoted path with spaces, or a missing service program.
        Low       A program file that does not exist.
        Info      A command line that the script cannot read with certainty.

    The script is report-only by default. With -Fix, it adds quotes around the program path
    only when that path names an existing file, and only for registry values (not scheduled
    tasks). It never changes a value that it cannot read with certainty, or a per-user value
    that uses an environment variable (the SYSTEM account expands these to other folders).
    Before a change, the script writes each old and new value to a JSON file in the Backup
    folder next to the log. -RestoreFrom writes the old values back from that file.

    With no -ComputerName, the script runs on this computer (ConfigMgr script, package or
    task sequence step under SYSTEM). With -ComputerName, it runs through PowerShell
    remoting (WinRM). Per-user values are read only for users whose hive is loaded (signed
    in), plus the hives that the SYSTEM account can see.

    Exit codes:
        0  No finding, or every finding was fixed.
        1  One or more findings are open.
        2  A fix or restore failed, or an error stopped the script.
        3  Not run: -Fix or -RestoreFrom needs administrator rights, or the restore file
           was not found.
        4  A remote computer did not answer (WinRM).

.PARAMETER ComputerName
    Computers to check: a short name, NetBIOS name, FQDN or IP address. Accepts pipeline
    input. With no value, the script runs on this computer.

.PARAMETER Credential
    Credential for the remote connection.

.PARAMETER ThrottleLimit
    Most remote computers at the same time. Default: 32.

.PARAMETER Source
    Places to read. Default: all.

.PARAMETER IncludeMissing
    Also report quoted or space-free program paths to files that do not exist. Default: on.
    Use -IncludeMissing:$false for the unquoted paths only.

.PARAMETER Fix
    Add quotes to the fixable findings.

.PARAMETER RestoreFrom
    A backup JSON file from an earlier -Fix run on the same computer. Writes the old values
    back where the value is still the one that -Fix wrote.

.PARAMETER LogPath
    Log file on each target. Default: %windir%\CCM\Logs\FindUnquotedExecutablePath.log when
    that folder exists, else %windir%\Logs\WindowsRepair\FindUnquotedExecutablePath.log.

.EXAMPLE
    .\Find-UnquotedExecutablePath.ps1 | Select-Object -ExpandProperty Findings | Format-Table Severity, Source, Location, Value

    Lists the findings on this computer.

.EXAMPLE
    .\Find-UnquotedExecutablePath.ps1 -ComputerName SRV01, SRV02 -Source Service, Uninstall -Fix -WhatIf

    Shows which service and uninstall values a fix would change on two servers.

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

    [ValidateSet('Service', 'ScheduledTask', 'Uninstall', 'ClassesCommand', 'Run', 'ActiveSetup')]
    [string[]]$Source = @('Service', 'ScheduledTask', 'Uninstall', 'ClassesCommand', 'Run', 'ActiveSetup'),

    [switch]$IncludeMissing = $true,

    [switch]$Fix,

    [string]$RestoreFrom,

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
            Component = 'FindUnquotedExecutablePath'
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

        function Resolve-CommandLinePath {
            # Finds the program part of a command line the way CreateProcess reads an unquoted
            # line: from the left, the first run of text that names an existing file.
            param (
                [AllowEmptyString()]
                [string]$CommandLine,
                [scriptblock]$TestFile = { param ([string]$Path) [System.IO.File]::Exists($Path) },
                [scriptblock]$Expand = { param ([string]$Text) [Environment]::ExpandEnvironmentVariables($Text) }
            )
            $objOut = [pscustomobject]@{
                Kind = 'Empty'
                RawPath = ''
                Path = ''
                Arguments = ''
                Exists = $false
                HijackPath = @()
            }
            $strLine = ([string]$CommandLine).Trim()
            if ($strLine.Length -eq 0) {
                return $objOut
            }
            if ($strLine.StartsWith('"')) {
                $intEnd = $strLine.IndexOf('"', 1)
                if ($intEnd -lt 0) {
                    $objOut.Kind = 'Unparsed'
                    return $objOut
                }
                $objOut.Kind = 'Quoted'
                $objOut.RawPath = $strLine.Substring(1, $intEnd - 1)
                $objOut.Arguments = $strLine.Substring($intEnd + 1).Trim()
            } elseif ($strLine -match '^(\\\?\?\\|\\SystemRoot\\)') {
                $objOut.Kind = 'KernelPath'
                $objOut.RawPath = $strLine
                return $objOut
            } else {
                $arrEnd = @([regex]::Matches($strLine, '\.(exe|com|bat|cmd)(?=\s|$)', 'IgnoreCase') | ForEach-Object -Process { $_.Index + $_.Length })
                $strPick = ''
                foreach ($intEndAt in $arrEnd) {
                    $strCandidate = $strLine.Substring(0, $intEndAt)
                    if ($strPick -eq '') {
                        $strPick = $strCandidate
                    }
                    if (& $TestFile (& $Expand $strCandidate)) {
                        $strPick = $strCandidate
                        break
                    }
                }
                if ($strPick -eq '') {
                    $listMatch = New-Object -TypeName 'System.Collections.Generic.List[string]'
                    $arrSpace = @([regex]::Matches($strLine, '\s') | ForEach-Object -Process { $_.Index }) + @($strLine.Length)
                    foreach ($intAt in $arrSpace) {
                        $strCandidate = $strLine.Substring(0, $intAt)
                        $strExpanded = & $Expand $strCandidate
                        if ((& $TestFile $strExpanded) -or (& $TestFile ($strExpanded + '.exe'))) {
                            $listMatch.Add($strCandidate)
                        }
                    }
                    if ($listMatch.Count -gt 0) {
                        # Shorter matches are the files that CreateProcess would run in place of
                        # the intended one. They come back as HijackPath.
                        $strPick = $listMatch[$listMatch.Count - 1]
                    } elseif ($strLine.IndexOf(' ') -lt 0) {
                        $strPick = $strLine
                    } else {
                        $strFirst = $strLine.Substring(0, $strLine.IndexOf(' '))
                        if ($strFirst.IndexOf('\') -lt 0) {
                            $objOut.Kind = 'SearchPath'
                            $objOut.RawPath = $strFirst
                            $objOut.Path = & $Expand $strFirst
                            $objOut.Arguments = $strLine.Substring($strFirst.Length).Trim()
                        } else {
                            $objOut.Kind = 'Unparsed'
                        }
                        return $objOut
                    }
                }
                $objOut.RawPath = $strPick
                $objOut.Arguments = $strLine.Substring($strPick.Length).Trim()
                if ($strPick -match '\s') {
                    $objOut.Kind = 'Unquoted'
                } else {
                    $objOut.Kind = 'NoSpace'
                }
            }
            $objOut.Path = & $Expand $objOut.RawPath
            if ($objOut.Path.IndexOf('\') -lt 0) {
                if ($objOut.Kind -eq 'NoSpace') {
                    $objOut.Kind = 'SearchPath'
                }
                return $objOut
            }
            if (($objOut.Kind -ne 'Unquoted') -and ($objOut.Path -notmatch '^([A-Za-z]:\\|\\\\)')) {
                $objOut.Kind = 'Relative'
                return $objOut
            }
            $objOut.Exists = [bool](& $TestFile $objOut.Path)
            if ((-not $objOut.Exists) -and ($objOut.Path -notmatch '\.[A-Za-z0-9]{1,4}$')) {
                $objOut.Exists = [bool](& $TestFile ($objOut.Path + '.exe'))
            }
            if ($objOut.Kind -eq 'Unquoted') {
                $listHijack = New-Object -TypeName 'System.Collections.Generic.List[string]'
                foreach ($objSpace in [regex]::Matches($objOut.Path, '\s')) {
                    $strCandidate = $objOut.Path.Substring(0, $objSpace.Index)
                    foreach ($strTry in @($strCandidate, ($strCandidate + '.exe'))) {
                        if (& $TestFile $strTry) {
                            $listHijack.Add($strTry)
                        }
                    }
                }
                $objOut.HijackPath = $listHijack.ToArray()
            }
            return $objOut
        }

        $hashBase = @{
            HKLM = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
            HKU = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::Users, [Microsoft.Win32.RegistryView]::Registry64)
        }

        function Get-RegistryBase {
            param ([string]$Hive)
            return $hashBase[$Hive]
        }

        $listItem = New-Object -TypeName 'System.Collections.Generic.List[object]'

        function Add-RegistryValue {
            param (
                [string]$SourceName,
                [string]$Hive,
                [string]$KeyPath,
                [string]$ValueName,
                [string]$Extra = ''
            )
            $objBase = Get-RegistryBase -Hive $Hive
            try {
                $objKey = $objBase.OpenSubKey($KeyPath, $false)
                if ($null -eq $objKey) {
                    return
                }
                try {
                    if ($null -eq $objKey.GetValue($ValueName)) {
                        return
                    }
                    $objKind = $objKey.GetValueKind($ValueName)
                    if (($objKind -ne [Microsoft.Win32.RegistryValueKind]::String) -and ($objKind -ne [Microsoft.Win32.RegistryValueKind]::ExpandString)) {
                        return
                    }
                    $strValue = [string]$objKey.GetValue($ValueName, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
                    $listItem.Add([pscustomobject]@{
                        Source = $SourceName
                        Hive = $Hive
                        KeyPath = $KeyPath
                        ValueName = $ValueName
                        Kind = [string]$objKind
                        Value = $strValue
                        Extra = $Extra
                    })
                } finally {
                    $objKey.Dispose()
                }
            } catch {
                Write-RepairLog -Level 'Warning' -Message ('{0}\{1} not read: {2}' -f $Hive, $KeyPath, $_.Exception.Message)
            }
        }

        function Get-SubKeyName {
            param (
                [string]$Hive,
                [string]$KeyPath
            )
            $objBase = Get-RegistryBase -Hive $Hive
            try {
                $objKey = $objBase.OpenSubKey($KeyPath, $false)
                if ($null -eq $objKey) {
                    return @()
                }
                try {
                    return $objKey.GetSubKeyNames()
                } finally {
                    $objKey.Dispose()
                }
            } catch {
                return @()
            }
        }

        function Get-ValueName {
            param (
                [string]$Hive,
                [string]$KeyPath
            )
            $objBase = Get-RegistryBase -Hive $Hive
            try {
                $objKey = $objBase.OpenSubKey($KeyPath, $false)
                if ($null -eq $objKey) {
                    return @()
                }
                try {
                    return $objKey.GetValueNames()
                } finally {
                    $objKey.Dispose()
                }
            } catch {
                return @()
            }
        }

        function Set-RegistryText {
            param (
                [string]$Hive,
                [string]$KeyPath,
                [string]$ValueName,
                [string]$Kind,
                [string]$Value
            )
            $objKey = (Get-RegistryBase -Hive $Hive).OpenSubKey($KeyPath, $true)
            if ($null -eq $objKey) {
                throw ('The key {0}\{1} does not exist.' -f $Hive, $KeyPath)
            }
            try {
                $objKey.SetValue($ValueName, $Value, [Microsoft.Win32.RegistryValueKind]$Kind)
            } finally {
                $objKey.Dispose()
            }
        }

        function Get-RegistryText {
            param (
                [string]$Hive,
                [string]$KeyPath,
                [string]$ValueName
            )
            $objKey = (Get-RegistryBase -Hive $Hive).OpenSubKey($KeyPath, $false)
            if ($null -eq $objKey) {
                return $null
            }
            try {
                return $objKey.GetValue($ValueName, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
            } finally {
                $objKey.Dispose()
            }
        }

        $objResult = [pscustomobject][ordered]@{
            ComputerName = $env:COMPUTERNAME
            Status = 'Clean'
            ExitCode = 0
            Message = ''
            FindingCount = 0
            FixedCount = 0
            Findings = @()
            BackupPath = ''
            LogPath = $hashLog.Path
        }

        if (-not [string]::IsNullOrEmpty($Settings.RestoreFrom)) {
            if (-not (Test-RepairAdmin)) {
                $objResult.Status = 'NotRun'
                $objResult.ExitCode = 3
                $objResult.Message = 'A restore needs administrator rights.'
                Write-RepairLog -Level 'Error' -Message $objResult.Message
                return $objResult
            }
            if (-not (Test-Path -LiteralPath $Settings.RestoreFrom -PathType Leaf)) {
                $objResult.Status = 'NotRun'
                $objResult.ExitCode = 3
                $objResult.Message = ('The restore file {0} was not found on {1}.' -f $Settings.RestoreFrom, $env:COMPUTERNAME)
                Write-RepairLog -Level 'Error' -Message $objResult.Message
                return $objResult
            }
            # Windows PowerShell 5.1 sends a JSON array down the pipeline as one object.
            $objBackup = Get-Content -LiteralPath $Settings.RestoreFrom -Raw | ConvertFrom-Json
            $arrBackup = @($objBackup)
            $intRestored = 0
            $intSkipped = 0
            $intFailed = 0
            foreach ($objEntry in $arrBackup) {
                $strNow = Get-RegistryText -Hive $objEntry.Hive -KeyPath $objEntry.KeyPath -ValueName $objEntry.ValueName
                if ($strNow -ne $objEntry.NewValue) {
                    $intSkipped++
                    Write-RepairLog -Level 'Warning' -Message ('Not restored, the value changed after the fix: {0}\{1} [{2}]' -f $objEntry.Hive, $objEntry.KeyPath, $objEntry.ValueName)
                    continue
                }
                if ($Settings.WhatIf) {
                    Write-RepairLog -Message ('What if: restore {0}\{1} [{2}] to {3}' -f $objEntry.Hive, $objEntry.KeyPath, $objEntry.ValueName, $objEntry.OldValue)
                    $intRestored++
                    continue
                }
                try {
                    Set-RegistryText -Hive $objEntry.Hive -KeyPath $objEntry.KeyPath -ValueName $objEntry.ValueName -Kind $objEntry.Kind -Value $objEntry.OldValue
                    $intRestored++
                    Write-RepairLog -Message ('Restored {0}\{1} [{2}] to {3}' -f $objEntry.Hive, $objEntry.KeyPath, $objEntry.ValueName, $objEntry.OldValue)
                } catch {
                    $intFailed++
                    Write-RepairLog -Level 'Error' -Message ('Restore failed for {0}\{1} [{2}]: {3}' -f $objEntry.Hive, $objEntry.KeyPath, $objEntry.ValueName, $_.Exception.Message)
                }
            }
            $objResult.Status = 'Restored'
            if ($Settings.WhatIf) {
                $objResult.Status = 'WhatIf'
            }
            $objResult.Message = ('Restore: {0} restored, {1} skipped (changed after the fix), {2} failed.' -f $intRestored, $intSkipped, $intFailed)
            if ($intFailed -gt 0) {
                $objResult.Status = 'RestoreFailed'
                $objResult.ExitCode = 2
            }
            Write-RepairLog -Message $objResult.Message
            return $objResult
        }

        Write-RepairLog -Message ('Start: unquoted path check on {0}, sources {1}, fix {2}, WhatIf {3}.' -f $env:COMPUTERNAME, ($Settings.Source -join ','), $Settings.Fix, $Settings.WhatIf)
        $arrSource = @($Settings.Source)
        $arrUserSid = @(Get-SubKeyName -Hive 'HKU' -KeyPath '' | Where-Object -FilterScript { $_ -match '^S-1-5-21-[\d-]+$' })

        if ($arrSource -contains 'Service') {
            $strServices = 'SYSTEM\CurrentControlSet\Services'
            foreach ($strName in (Get-SubKeyName -Hive 'HKLM' -KeyPath $strServices)) {
                $strAccount = [string](Get-RegistryText -Hive 'HKLM' -KeyPath ($strServices + '\' + $strName) -ValueName 'ObjectName')
                Add-RegistryValue -SourceName 'Service' -Hive 'HKLM' -KeyPath ($strServices + '\' + $strName) -ValueName 'ImagePath' -Extra $strAccount
            }
        }

        $listUninstallRoot = New-Object -TypeName 'System.Collections.Generic.List[object]'
        $listRunRoot = New-Object -TypeName 'System.Collections.Generic.List[object]'
        foreach ($strPrefix in @('SOFTWARE', 'SOFTWARE\WOW6432Node')) {
            $listUninstallRoot.Add(@('HKLM', ($strPrefix + '\Microsoft\Windows\CurrentVersion\Uninstall')))
            $listRunRoot.Add(@('HKLM', ($strPrefix + '\Microsoft\Windows\CurrentVersion\Run')))
            $listRunRoot.Add(@('HKLM', ($strPrefix + '\Microsoft\Windows\CurrentVersion\RunOnce')))
            foreach ($strSid in $arrUserSid) {
                $listUninstallRoot.Add(@('HKU', ($strSid + '\' + $strPrefix + '\Microsoft\Windows\CurrentVersion\Uninstall')))
                $listRunRoot.Add(@('HKU', ($strSid + '\' + $strPrefix + '\Microsoft\Windows\CurrentVersion\Run')))
                $listRunRoot.Add(@('HKU', ($strSid + '\' + $strPrefix + '\Microsoft\Windows\CurrentVersion\RunOnce')))
            }
        }
        if ($arrSource -contains 'Uninstall') {
            foreach ($arrRoot in $listUninstallRoot) {
                foreach ($strName in (Get-SubKeyName -Hive $arrRoot[0] -KeyPath $arrRoot[1])) {
                    foreach ($strValueName in @('UninstallString', 'QuietUninstallString', 'ModifyPath')) {
                        Add-RegistryValue -SourceName 'Uninstall' -Hive $arrRoot[0] -KeyPath ($arrRoot[1] + '\' + $strName) -ValueName $strValueName
                    }
                }
            }
        }
        if ($arrSource -contains 'Run') {
            foreach ($arrRoot in $listRunRoot) {
                foreach ($strValueName in (Get-ValueName -Hive $arrRoot[0] -KeyPath $arrRoot[1])) {
                    Add-RegistryValue -SourceName 'Run' -Hive $arrRoot[0] -KeyPath $arrRoot[1] -ValueName $strValueName
                }
            }
        }
        if ($arrSource -contains 'ActiveSetup') {
            foreach ($strPrefix in @('SOFTWARE', 'SOFTWARE\WOW6432Node')) {
                $strRoot = $strPrefix + '\Microsoft\Active Setup\Installed Components'
                foreach ($strName in (Get-SubKeyName -Hive 'HKLM' -KeyPath $strRoot)) {
                    Add-RegistryValue -SourceName 'ActiveSetup' -Hive 'HKLM' -KeyPath ($strRoot + '\' + $strName) -ValueName 'StubPath'
                }
            }
        }
        if ($arrSource -contains 'ClassesCommand') {
            $listClassRoot = New-Object -TypeName 'System.Collections.Generic.List[object]'
            $listClassRoot.Add(@('HKLM', 'SOFTWARE\Classes'))
            $listClassRoot.Add(@('HKLM', 'SOFTWARE\WOW6432Node\Classes'))
            foreach ($strSid in $arrUserSid) {
                $listClassRoot.Add(@('HKU', ($strSid + '_Classes')))
            }
            foreach ($arrRoot in $listClassRoot) {
                foreach ($strClass in (Get-SubKeyName -Hive $arrRoot[0] -KeyPath $arrRoot[1])) {
                    $strShell = $arrRoot[1] + '\' + $strClass + '\shell'
                    foreach ($strVerb in (Get-SubKeyName -Hive $arrRoot[0] -KeyPath $strShell)) {
                        Add-RegistryValue -SourceName 'ClassesCommand' -Hive $arrRoot[0] -KeyPath ($strShell + '\' + $strVerb + '\command') -ValueName ''
                    }
                }
            }
        }
        if ($arrSource -contains 'ScheduledTask') {
            try {
                foreach ($objTask in @(Get-ScheduledTask -ErrorAction Stop)) {
                    foreach ($objAction in @($objTask.Actions)) {
                        # A COM handler action has no Execute property.
                        if (($null -eq $objAction.PSObject.Properties['Execute']) -or [string]::IsNullOrEmpty($objAction.Execute)) {
                            continue
                        }
                        $listItem.Add([pscustomobject]@{
                            Source = 'ScheduledTask'
                            Hive = ''
                            KeyPath = ($objTask.TaskPath + $objTask.TaskName)
                            ValueName = 'Execute'
                            Kind = ''
                            Value = $objAction.Execute
                            Extra = [string]$objTask.Principal.UserId
                        })
                    }
                }
            } catch {
                Write-RepairLog -Level 'Warning' -Message ('Scheduled tasks not read: {0}' -f $_.Exception.Message)
            }
        }
        Write-RepairLog -Message ('Values read: {0}. Signed-in user hives: {1}.' -f $listItem.Count, $arrUserSid.Count)

        $listFinding = New-Object -TypeName 'System.Collections.Generic.List[object]'
        foreach ($objItem in $listItem) {
            $strValue = $objItem.Value
            if (($objItem.Source -eq 'ScheduledTask') -and (-not $strValue.StartsWith('"'))) {
                # The Execute field holds only the program; it has no arguments to split off.
                $strValue = $strValue.Trim()
                if ($strValue -match '\s') {
                    $strValue = $strValue + ' '
                }
            }
            $objParse = Resolve-CommandLinePath -CommandLine $strValue
            if (($objItem.Source -eq 'ScheduledTask') -and ($objParse.Kind -eq 'Unparsed')) {
                $objParse.Kind = 'Unquoted'
                $objParse.RawPath = $objItem.Value.Trim()
                $objParse.Path = [Environment]::ExpandEnvironmentVariables($objParse.RawPath)
                $objParse.Exists = [System.IO.File]::Exists($objParse.Path)
            }
            $strIssue = ''
            $strSeverity = ''
            if ($objParse.Kind -eq 'Unquoted') {
                $strIssue = 'UnquotedPathWithSpace'
                $strSeverity = 'Medium'
                if (($objItem.Source -eq 'Service') -and (([string]::IsNullOrEmpty($objItem.Extra)) -or ($objItem.Extra -eq 'LocalSystem'))) {
                    $strSeverity = 'High'
                }
                if (@($objParse.HijackPath).Count -gt 0) {
                    $strIssue = 'HijackFileExists'
                    $strSeverity = 'Critical'
                }
            } elseif ($objParse.Kind -eq 'Unparsed') {
                if ($objItem.Value -match '\s') {
                    $strIssue = 'Unparsed'
                    $strSeverity = 'Info'
                }
            }
            if (($strIssue -eq '') -and $Settings.IncludeMissing -and (($objParse.Kind -eq 'Quoted') -or ($objParse.Kind -eq 'NoSpace')) -and ($objParse.Path.IndexOf('\') -ge 0) -and (-not $objParse.Exists) -and ($objParse.Path -notmatch '%') -and (-not (($objItem.Hive -eq 'HKU') -and ($objParse.RawPath -match '%')))) {
                $strIssue = 'MissingBinary'
                $strSeverity = 'Low'
                if ($objItem.Source -eq 'Service') {
                    $strSeverity = 'Medium'
                }
            }
            if ($strIssue -eq '') {
                continue
            }
            $boolUserVariable = ($objItem.Hive -eq 'HKU') -and ($objParse.RawPath -match '%')
            $boolFixable = ($objParse.Kind -eq 'Unquoted') -and $objParse.Exists -and ($objItem.Source -ne 'ScheduledTask') -and (-not $boolUserVariable)
            $strNew = ''
            if ($boolFixable) {
                $strNew = '"' + $objParse.RawPath + '"'
                if ($objParse.Arguments.Length -gt 0) {
                    $strNew += ' ' + $objParse.Arguments
                }
            }
            $strLocation = $objItem.KeyPath
            if ($objItem.Hive -ne '') {
                $strLocation = ('{0}\{1}' -f $objItem.Hive, $objItem.KeyPath)
            }
            $listFinding.Add([pscustomobject][ordered]@{
                Severity = $strSeverity
                Issue = $strIssue
                Source = $objItem.Source
                Location = $strLocation
                ValueName = $objItem.ValueName
                Value = $objItem.Value
                Program = $objParse.Path
                ProgramExists = $objParse.Exists
                HijackPath = @($objParse.HijackPath)
                RunAs = $objItem.Extra
                Fixable = $boolFixable
                NewValue = $strNew
                Fixed = $false
                Hive = $objItem.Hive
                KeyPath = $objItem.KeyPath
                Kind = $objItem.Kind
            })
        }
        foreach ($objFinding in $listFinding) {
            Write-RepairLog -Level 'Warning' -Message ('{0} {1} {2} {3} [{4}] = {5}' -f $objFinding.Severity, $objFinding.Issue, $objFinding.Source, $objFinding.Location, $objFinding.ValueName, $objFinding.Value)
        }

        $intFixFailed = 0
        if ($Settings.Fix) {
            $arrFixable = @($listFinding | Where-Object -FilterScript { $_.Fixable })
            if ($arrFixable.Count -gt 0) {
                if ($Settings.WhatIf) {
                    foreach ($objFinding in $arrFixable) {
                        Write-RepairLog -Message ('What if: set {0} [{1}] to {2}' -f $objFinding.Location, $objFinding.ValueName, $objFinding.NewValue)
                    }
                } elseif (-not (Test-RepairAdmin)) {
                    $objResult.Status = 'NotRun'
                    $objResult.ExitCode = 3
                    $objResult.Message = 'The fix needs administrator rights.'
                    $objResult.Findings = @($listFinding | Select-Object -Property * -ExcludeProperty 'Hive', 'KeyPath', 'Kind')
                    $objResult.FindingCount = $listFinding.Count
                    Write-RepairLog -Level 'Error' -Message $objResult.Message
                    return $objResult
                } else {
                    $strBackupFolder = Join-Path -Path ([System.IO.Path]::GetDirectoryName($hashLog.Path)) -ChildPath 'Backup'
                    if (-not (Test-Path -LiteralPath $strBackupFolder)) {
                        [void](New-Item -Path $strBackupFolder -ItemType Directory -Force)
                    }
                    $strBackup = Join-Path -Path $strBackupFolder -ChildPath ('UnquotedPathFix-{0}.json' -f (Get-Date).ToString('yyyyMMdd-HHmmss'))
                    $arrBackup = @($arrFixable | ForEach-Object -Process {
                        [pscustomobject][ordered]@{
                            Hive = $_.Hive
                            KeyPath = $_.KeyPath
                            ValueName = $_.ValueName
                            Kind = $_.Kind
                            OldValue = $_.Value
                            NewValue = $_.NewValue
                        }
                    })
                    Set-Content -LiteralPath $strBackup -Value (ConvertTo-Json -InputObject $arrBackup -Depth 3) -Encoding UTF8
                    $objResult.BackupPath = $strBackup
                    Write-RepairLog -Message ('Backup of {0} value(s): {1}' -f $arrBackup.Count, $strBackup)
                    foreach ($objFinding in $arrFixable) {
                        try {
                            $strNow = Get-RegistryText -Hive $objFinding.Hive -KeyPath $objFinding.KeyPath -ValueName $objFinding.ValueName
                            if ($strNow -ne $objFinding.Value) {
                                throw 'The value changed during the run.'
                            }
                            Set-RegistryText -Hive $objFinding.Hive -KeyPath $objFinding.KeyPath -ValueName $objFinding.ValueName -Kind $objFinding.Kind -Value $objFinding.NewValue
                            $objFinding.Fixed = $true
                            Write-RepairLog -Message ('Fixed {0} [{1}]: {2}' -f $objFinding.Location, $objFinding.ValueName, $objFinding.NewValue)
                        } catch {
                            $intFixFailed++
                            Write-RepairLog -Level 'Error' -Message ('Fix failed for {0} [{1}]: {2}' -f $objFinding.Location, $objFinding.ValueName, $_.Exception.Message)
                        }
                    }
                }
            }
        }

        $intFixed = @($listFinding | Where-Object -FilterScript { $_.Fixed }).Count
        $intOpen = $listFinding.Count - $intFixed
        $objResult.Findings = @($listFinding | Select-Object -Property * -ExcludeProperty 'Hive', 'KeyPath', 'Kind')
        $objResult.FindingCount = $listFinding.Count
        $objResult.FixedCount = $intFixed
        # Scheduled tasks and missing programs are report only. A caller reads this to know
        # if a repair can change anything.
        Add-Member -InputObject $objResult -MemberType NoteProperty -Name 'CanRepair' -Value (@($listFinding | Where-Object -FilterScript { $_.Fixable -and -not $_.Fixed }).Count -gt 0)
        $hashCount = @{}
        foreach ($objFinding in $listFinding) {
            $hashCount[$objFinding.Severity] = 1 + [int]$hashCount[$objFinding.Severity]
        }
        $strCounts = (@('Critical', 'High', 'Medium', 'Low', 'Info') | ForEach-Object -Process { '{0} {1}' -f $_, [int]$hashCount[$_] }) -join ', '
        if ($intFixFailed -gt 0) {
            $objResult.Status = 'FixFailed'
            $objResult.ExitCode = 2
        } elseif ($intOpen -gt 0) {
            $objResult.Status = 'FindingsOpen'
            $objResult.ExitCode = 1
        } elseif ($intFixed -gt 0) {
            $objResult.Status = 'Fixed'
        }
        $objResult.Message = ('{0} finding(s) ({1}). Fixed {2}, failed {3}, open {4}.' -f $listFinding.Count, $strCounts, $intFixed, $intFixFailed, $intOpen)
        if ($Settings.Fix -and $Settings.WhatIf) {
            $objResult.Message += (' What if: {0} value(s) would get quotes.' -f @($listFinding | Where-Object -FilterScript { $_.Fixable }).Count)
        }
        Write-RepairLog -Message $objResult.Message
        return $objResult
    }

    $hashSettings = @{
        Source = $Source
        IncludeMissing = [bool]$IncludeMissing
        Fix = [bool]$Fix
        RestoreFrom = $RestoreFrom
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
