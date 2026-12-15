<#
.SYNOPSIS
    Checks the WMI repository and repairs it in the order that Microsoft recommends.

.DESCRIPTION
    Checks:
        - 'winmgmt /verifyrepository' (inconsistent repository: exit code 1358).
        - Test queries: Win32_OperatingSystem, the StdRegProv class in root\default, and
          SMS_Client in root\ccm when the ConfigMgr client is installed.

    Repair, in the order from the Microsoft Learn WMI troubleshooting guide:
        1. 'winmgmt /backup' to the Backup folder next to the log.
        2. 'winmgmt /salvagerepository' when the repository is inconsistent. This keeps the
           readable data.
        3. With -RecompileMofs: set winmgmt to disabled and stop it, register each DLL in
           %windir%\System32\wbem again (regsvr32 /s), set winmgmt to automatic and start it,
           then compile each .mof and .mfl file again (mofcomp), except the uninstall files.
           Services that stopped with winmgmt start again.
        4. With -AllowReset, and only when the salvage did not work:
           'winmgmt /resetrepository'. This puts the repository back to the state after the
           operating system install. Microsoft does not recommend it as a first step. Each
           product that adds WMI classes must then repair itself (for example the ConfigMgr
           client).
        5. With -RepairConfigMgrClient: starts %windir%\CCM\ccmrepair.exe.

    The script never deletes the repository folder.

    With no -ComputerName, the script runs on this computer (ConfigMgr script, package or
    task sequence step under SYSTEM). With -ComputerName, it runs through PowerShell
    remoting (WinRM). A broken WMI does not stop WinRM.

    Exit codes:
        0  WMI is good, or the repair worked.
        1  A problem was found and not repaired (-ReportOnly, -WhatIf, or a query failure that
           needs -RecompileMofs).
        2  The repair failed, or an error stopped the script.
        3  Not run: the repair needs administrator rights.
        4  A remote computer did not answer (WinRM).

.PARAMETER ComputerName
    Computers to repair: a short name, NetBIOS name, FQDN or IP address. Accepts pipeline
    input. With no value, the script runs on this computer.

.PARAMETER Credential
    Credential for the remote connection.

.PARAMETER ThrottleLimit
    Most remote computers at the same time. Default: 32.

.PARAMETER ReportOnly
    Run the checks and change nothing.

.PARAMETER RecompileMofs
    Register the WMI DLLs and compile the MOF files again (step 3).

.PARAMETER AllowReset
    Permit 'winmgmt /resetrepository' when the salvage does not work (step 4).

.PARAMETER RepairConfigMgrClient
    Start ccmrepair.exe after the repair (step 5).

.PARAMETER LogPath
    Log file on each target. Default: %windir%\CCM\Logs\RepairWmiRepository.log when that
    folder exists, else %windir%\Logs\WindowsRepair\RepairWmiRepository.log.

.EXAMPLE
    .\Repair-WmiRepository.ps1 -ReportOnly -ComputerName PC01, PC02

    Checks WMI on two computers.

.EXAMPLE
    .\Repair-WmiRepository.ps1 -RecompileMofs -RepairConfigMgrClient

    Repairs WMI on this computer and then repairs the ConfigMgr client.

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

    [switch]$ReportOnly,

    [switch]$RecompileMofs,

    [switch]$AllowReset,

    [switch]$RepairConfigMgrClient,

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
            Component = 'RepairWmiRepository'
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

        $strWbem = Join-Path -Path $env:windir -ChildPath 'System32\wbem'
        $strWinmgmt = Join-Path -Path $strWbem -ChildPath 'winmgmt.exe'
        $boolCcm = Test-Path -LiteralPath (Join-Path -Path $env:windir -ChildPath 'CCM\CcmExec.exe')

        function Test-WmiRepository {
            $objRun = Invoke-RepairNative -FilePath $strWinmgmt -ArgumentList @('/verifyrepository')
            $strText = $objRun.Output -join ' '
            $boolGood = ($objRun.ExitCode -eq 0) -and ($strText -notmatch 'inconsistent')
            [pscustomobject]@{
                Consistent = $boolGood
                ExitCode = $objRun.ExitCode
                Text = $strText
            }
        }

        function Test-WmiQuery {
            $listFail = New-Object -TypeName 'System.Collections.Generic.List[string]'
            try {
                [void](Get-CimInstance -ClassName 'Win32_OperatingSystem' -ErrorAction Stop)
            } catch {
                $listFail.Add('Win32_OperatingSystem: ' + $_.Exception.Message)
            }
            try {
                [void](Get-CimClass -Namespace 'root\default' -ClassName 'StdRegProv' -ErrorAction Stop)
            } catch {
                $listFail.Add('root\default StdRegProv: ' + $_.Exception.Message)
            }
            if ($boolCcm) {
                try {
                    [void](Get-CimInstance -Namespace 'root\ccm' -ClassName 'SMS_Client' -ErrorAction Stop)
                } catch {
                    $listFail.Add('root\ccm SMS_Client: ' + $_.Exception.Message)
                }
            }
            return $listFail.ToArray()
        }

        Write-RepairLog -Message ('Start: WMI check on {0}, report only {1}, recompile {2}, allow reset {3}, WhatIf {4}.' -f $env:COMPUTERNAME, $Settings.ReportOnly, $Settings.RecompileMofs, $Settings.AllowReset, $Settings.WhatIf)
        $objResult = [pscustomobject][ordered]@{
            ComputerName = $env:COMPUTERNAME
            Status = 'Healthy'
            ExitCode = 0
            Message = ''
            RepositoryBefore = ''
            RepositoryAfter = ''
            QueryFailures = @()
            Actions = @()
            BackupPath = ''
            LogPath = $hashLog.Path
        }

        $objRepo = Test-WmiRepository
        $arrQueryFail = @(Test-WmiQuery)
        $objResult.RepositoryBefore = $objRepo.Text
        $objResult.QueryFailures = $arrQueryFail
        Write-RepairLog -Message ('verifyrepository exit code {0}: {1}' -f $objRepo.ExitCode, $objRepo.Text)
        foreach ($strFail in $arrQueryFail) {
            Write-RepairLog -Level 'Warning' -Message ('Query failed: {0}' -f $strFail)
        }

        $boolProblem = (-not $objRepo.Consistent) -or ($arrQueryFail.Count -gt 0)
        $boolWork = (-not $objRepo.Consistent) -or $Settings.RecompileMofs -or $Settings.RepairConfigMgrClient
        if ((-not $boolProblem) -and (-not $boolWork)) {
            $objResult.Message = 'The WMI repository is consistent and the test queries work.'
            Write-RepairLog -Message $objResult.Message
            return $objResult
        }
        if ($Settings.ReportOnly -or $Settings.WhatIf) {
            $objResult.Status = 'ProblemFound'
            $objResult.ExitCode = 1
            if (-not $boolProblem) {
                $objResult.Status = 'Healthy'
                $objResult.ExitCode = 0
            }
            $objResult.Message = ('Repository: {0} Query failures: {1}. Nothing was changed.' -f $objRepo.Text, $arrQueryFail.Count)
            if ($Settings.WhatIf) {
                $listPlan = New-Object -TypeName 'System.Collections.Generic.List[string]'
                $listPlan.Add('back up the repository')
                if (-not $objRepo.Consistent) {
                    $listPlan.Add('salvage the repository')
                }
                if ($Settings.RecompileMofs) {
                    $listPlan.Add('register the WMI DLLs and compile the MOF files again')
                }
                if ($Settings.RepairConfigMgrClient) {
                    $listPlan.Add('start ccmrepair.exe')
                }
                $objResult.Message = 'What if: ' + ($listPlan -join ', ') + '. ' + $objResult.Message
            }
            Write-RepairLog -Message $objResult.Message
            return $objResult
        }
        if (-not (Test-RepairAdmin)) {
            $objResult.Status = 'NotRun'
            $objResult.ExitCode = 3
            $objResult.Message = 'The WMI repair needs administrator rights.'
            Write-RepairLog -Level 'Error' -Message $objResult.Message
            return $objResult
        }

        $listAction = New-Object -TypeName 'System.Collections.Generic.List[string]'
        $strBackupFolder = Join-Path -Path ([System.IO.Path]::GetDirectoryName($hashLog.Path)) -ChildPath 'Backup'
        if (-not (Test-Path -LiteralPath $strBackupFolder)) {
            [void](New-Item -Path $strBackupFolder -ItemType Directory -Force)
        }
        $strBackup = Join-Path -Path $strBackupFolder -ChildPath ('WmiRepository-{0}.bak' -f (Get-Date).ToString('yyyyMMdd-HHmmss'))
        $objRun = Invoke-RepairNative -FilePath $strWinmgmt -ArgumentList @('/backup', $strBackup)
        if ($objRun.ExitCode -eq 0) {
            $objResult.BackupPath = $strBackup
            $listAction.Add('backup')
            Write-RepairLog -Message ('Repository backup: {0}' -f $strBackup)
        } else {
            Write-RepairLog -Level 'Warning' -Message ('The repository backup failed with code {0}: {1}' -f $objRun.ExitCode, ($objRun.Output -join ' '))
        }

        if (-not $objRepo.Consistent) {
            $objRun = Invoke-RepairNative -FilePath $strWinmgmt -ArgumentList @('/salvagerepository')
            $listAction.Add('salvage')
            Write-RepairLog -Message ('salvagerepository exit code {0}: {1}' -f $objRun.ExitCode, ($objRun.Output -join ' '))
            $objRepo = Test-WmiRepository
            if ((-not $objRepo.Consistent) -and $Settings.AllowReset) {
                $objRun = Invoke-RepairNative -FilePath $strWinmgmt -ArgumentList @('/resetrepository')
                $listAction.Add('reset')
                Write-RepairLog -Level 'Warning' -Message ('resetrepository exit code {0}: {1}' -f $objRun.ExitCode, ($objRun.Output -join ' '))
                $objRepo = Test-WmiRepository
            }
        }

        if ($Settings.RecompileMofs) {
            $arrDependent = @((Get-Service -Name 'winmgmt').DependentServices | Where-Object -FilterScript { $_.Status -eq 'Running' } | ForEach-Object -Process { $_.Name })
            $strSc = Join-Path -Path $env:windir -ChildPath 'System32\sc.exe'
            [void](Invoke-RepairNative -FilePath $strSc -ArgumentList @('config', 'winmgmt', 'start=', 'disabled'))
            try {
                Stop-Service -Name 'winmgmt' -Force -ErrorAction Stop
                (Get-Service -Name 'winmgmt').WaitForStatus('Stopped', [TimeSpan]::FromSeconds(60))
                Write-RepairLog -Message ('winmgmt stopped. Dependent services that ran: {0}' -f ($arrDependent -join ', '))
                $strRegsvr = Join-Path -Path $env:windir -ChildPath 'System32\regsvr32.exe'
                foreach ($objDll in @(Get-ChildItem -LiteralPath $strWbem -Filter '*.dll' -File)) {
                    $objReg = Invoke-RepairNative -FilePath $strRegsvr -ArgumentList @('/s', $objDll.FullName)
                    if ($objReg.ExitCode -ne 0) {
                        Write-RepairLog -Level 'Warning' -Message ('regsvr32 {0} returned {1}.' -f $objDll.Name, $objReg.ExitCode)
                    }
                }
                $listAction.Add('register DLLs')
            } catch {
                Write-RepairLog -Level 'Error' -Message ('winmgmt did not stop: {0}' -f $_.Exception.Message)
            } finally {
                [void](Invoke-RepairNative -FilePath $strSc -ArgumentList @('config', 'winmgmt', 'start=', 'auto'))
                Start-Service -Name 'winmgmt' -ErrorAction SilentlyContinue
            }
            $strMofcomp = Join-Path -Path $strWbem -ChildPath 'mofcomp.exe'
            $intMofFail = 0
            foreach ($objMof in @(Get-ChildItem -LiteralPath $strWbem -File | Where-Object -FilterScript { (($_.Extension -eq '.mof') -or ($_.Extension -eq '.mfl')) -and ($_.Name -notmatch 'uninstall') })) {
                $objMofRun = Invoke-RepairNative -FilePath $strMofcomp -ArgumentList @($objMof.FullName)
                if ($objMofRun.ExitCode -ne 0) {
                    $intMofFail++
                    Write-RepairLog -Level 'Warning' -Message ('mofcomp {0} returned {1}.' -f $objMof.Name, $objMofRun.ExitCode)
                }
            }
            $listAction.Add(('compile MOFs ({0} failed)' -f $intMofFail))
            foreach ($strName in $arrDependent) {
                Start-Service -Name $strName -ErrorAction SilentlyContinue
            }
            $objRepo = Test-WmiRepository
        }

        if ($Settings.RepairConfigMgrClient) {
            $strCcmRepair = Join-Path -Path $env:windir -ChildPath 'CCM\ccmrepair.exe'
            if (Test-Path -LiteralPath $strCcmRepair) {
                Start-Process -FilePath $strCcmRepair -WindowStyle Hidden
                $listAction.Add('ccmrepair started')
                Write-RepairLog -Message 'ccmrepair.exe started. It runs in the background; see ccmrepair.log.'
            } else {
                Write-RepairLog -Level 'Warning' -Message 'ccmrepair.exe is not on this computer.'
            }
        }

        $arrQueryAfter = @(Test-WmiQuery)
        $objResult.Actions = $listAction.ToArray()
        $objResult.RepositoryAfter = $objRepo.Text
        $objResult.QueryFailures = $arrQueryAfter
        if (-not $objRepo.Consistent) {
            $objResult.Status = 'RepairFailed'
            $objResult.ExitCode = 2
            $objResult.Message = 'The repository is still inconsistent: ' + $objRepo.Text
            if (-not $Settings.AllowReset) {
                $objResult.Message += ' Use -AllowReset to permit winmgmt /resetrepository.'
            }
        } elseif ($arrQueryAfter.Count -gt 0) {
            $objResult.Status = 'QueryFailure'
            $objResult.ExitCode = 2
            if (-not $Settings.RecompileMofs) {
                $objResult.ExitCode = 1
            }
            $objResult.Message = 'The repository is consistent, but queries fail: ' + ($arrQueryAfter -join ' | ')
            if (-not $Settings.RecompileMofs) {
                $objResult.Message += ' Use -RecompileMofs.'
            }
        } else {
            $objResult.Status = 'Repaired'
            $objResult.Message = 'WMI works. Actions: ' + ($listAction -join ', ') + '.'
        }
        Write-RepairLog -Message $objResult.Message
        return $objResult
    }

    $hashSettings = @{
        ReportOnly = [bool]$ReportOnly
        RecompileMofs = [bool]$RecompileMofs
        AllowReset = [bool]$AllowReset
        RepairConfigMgrClient = [bool]$RepairConfigMgrClient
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
