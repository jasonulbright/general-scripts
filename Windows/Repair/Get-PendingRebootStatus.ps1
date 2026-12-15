<#
.SYNOPSIS
    Reports whether a Windows computer waits for a restart, and why.

.DESCRIPTION
    Reads every common restart flag and returns one result object for each computer. The
    script only reads. It changes nothing.

    Flags that the script reads:
        - Component Based Servicing: RebootPending, RebootInProgress, PackagesPending.
        - Windows Update: Auto Update\RebootRequired.
        - Session Manager: PendingFileRenameOperations and PendingFileRenameOperations2.
        - Updates\UpdateExeVolatile (a value other than 0).
        - A computer rename: ActiveComputerName is not the same as ComputerName.
        - A domain join: Netlogon JoinDomain or AvoidSpnSet.
        - ConfigMgr client: CCM_ClientUtilities.DetermineIfRebootPending (when the client
          is installed).

    With no -ComputerName, the script runs on this computer. It works as a ConfigMgr script,
    a package program or a task sequence step under the SYSTEM account. With -ComputerName,
    the script runs on each computer through PowerShell remoting (WinRM).

    Exit codes:
        0  No restart is pending.
        1  A restart is pending.
        2  An error stopped the check.
        4  A remote computer did not answer (WinRM).
    With more than one computer, the code with the highest severity is returned
    (2, 4, 3, 1, 3010, 0).

.PARAMETER ComputerName
    Computers to check: a short name, NetBIOS name, FQDN or IP address. Accepts pipeline
    input. With no value, the script checks this computer.

.PARAMETER Credential
    Credential for the remote connection.

.PARAMETER ThrottleLimit
    Most remote computers at the same time. Default: 32.

.PARAMETER IgnorePendingFileRename
    Do not count PendingFileRenameOperations as a pending restart. Many installers leave
    these values and Windows clears them at the next start. The values are still listed.

.PARAMETER LogPath
    Log file on each target. Default: %windir%\CCM\Logs\GetPendingRebootStatus.log when that
    folder exists, else %windir%\Logs\WindowsRepair\GetPendingRebootStatus.log.

.EXAMPLE
    .\Get-PendingRebootStatus.ps1

    Checks this computer.

.EXAMPLE
    Get-Content .\servers.txt | .\Get-PendingRebootStatus.ps1 | Where-Object RebootPending | Format-Table ComputerName, Reasons

    Checks a list of servers and shows only those that wait for a restart.

.NOTES
    Version: 1.0.20261214.0
#>
[CmdletBinding()]
param (
    [Parameter(ValueFromPipeline = $true, ValueFromPipelineByPropertyName = $true)]
    [Alias('CN', 'DNSHostName', 'HostName')]
    [string[]]$ComputerName,

    [System.Management.Automation.PSCredential]$Credential,

    [ValidateRange(1, 1024)]
    [int]$ThrottleLimit = 32,

    [switch]$IgnorePendingFileRename,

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
            Component = 'GetPendingRebootStatus'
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

        function Get-RegistryValueSafe {
            param (
                [string]$Path,
                [string]$Name
            )
            try {
                $objItem = Get-ItemProperty -LiteralPath $Path -Name $Name -ErrorAction Stop
                return $objItem.$Name
            } catch {
                return $null
            }
        }

        Write-RepairLog -Message ('Start: pending restart check on {0}.' -f $env:COMPUTERNAME)
        $listReason = New-Object -TypeName 'System.Collections.Generic.List[string]'
        $strCbs = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing'
        foreach ($strKey in @('RebootPending', 'RebootInProgress', 'PackagesPending')) {
            if (Test-Path -LiteralPath (Join-Path -Path $strCbs -ChildPath $strKey)) {
                $listReason.Add('CBS ' + $strKey)
            }
        }
        if (Test-Path -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired') {
            $listReason.Add('Windows Update RebootRequired')
        }

        $strSessionManager = 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager'
        $listRename = New-Object -TypeName 'System.Collections.Generic.List[string]'
        foreach ($strName in @('PendingFileRenameOperations', 'PendingFileRenameOperations2')) {
            $arrValue = @(Get-RegistryValueSafe -Path $strSessionManager -Name $strName)
            # The value is pairs of source and target. An empty target means delete.
            for ($intIndex = 0; $intIndex -lt $arrValue.Count; $intIndex += 2) {
                $strSource = [string]$arrValue[$intIndex]
                if ([string]::IsNullOrEmpty($strSource)) {
                    continue
                }
                $strTarget = ''
                if (($intIndex + 1) -lt $arrValue.Count) {
                    $strTarget = [string]$arrValue[$intIndex + 1]
                }
                if ([string]::IsNullOrEmpty($strTarget)) {
                    $listRename.Add(('{0} -> (delete)' -f $strSource))
                } else {
                    $listRename.Add(('{0} -> {1}' -f $strSource, $strTarget))
                }
            }
        }
        if (($listRename.Count -gt 0) -and (-not $Settings.IgnorePendingFileRename)) {
            $listReason.Add(('Pending file rename ({0})' -f $listRename.Count))
        }

        $objVolatile = Get-RegistryValueSafe -Path 'HKLM:\SOFTWARE\Microsoft\Updates' -Name 'UpdateExeVolatile'
        if (($null -ne $objVolatile) -and ([int]$objVolatile -ne 0)) {
            $listReason.Add('UpdateExeVolatile')
        }

        $strActive = Get-RegistryValueSafe -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\ComputerName\ActiveComputerName' -Name 'ComputerName'
        $strPending = Get-RegistryValueSafe -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\ComputerName\ComputerName' -Name 'ComputerName'
        if ((-not [string]::IsNullOrEmpty($strPending)) -and ($strActive -ne $strPending)) {
            $listReason.Add(('Computer rename to {0}' -f $strPending))
        }

        $strNetlogon = 'HKLM:\SYSTEM\CurrentControlSet\Services\Netlogon'
        foreach ($strKey in @('JoinDomain', 'AvoidSpnSet')) {
            if (Test-Path -LiteralPath (Join-Path -Path $strNetlogon -ChildPath $strKey)) {
                $listReason.Add('Domain join ' + $strKey)
            }
        }

        $strConfigMgr = 'Not installed'
        if (Test-Path -LiteralPath (Join-Path -Path $env:windir -ChildPath 'CCM\CcmExec.exe')) {
            try {
                $objCcm = Invoke-CimMethod -Namespace 'root\ccm\ClientSDK' -ClassName 'CCM_ClientUtilities' -MethodName 'DetermineIfRebootPending' -ErrorAction Stop
                if ($objCcm.RebootPending -or $objCcm.IsHardRebootPending) {
                    $strConfigMgr = 'Pending'
                    $listReason.Add('ConfigMgr client')
                } else {
                    $strConfigMgr = 'Not pending'
                }
            } catch {
                $strConfigMgr = 'Query failed: ' + $_.Exception.Message
                Write-RepairLog -Level 'Warning' -Message ('ConfigMgr client query failed: {0}' -f $_.Exception.Message)
            }
        }

        $dtmBoot = $null
        $dblUptimeHours = $null
        try {
            $dtmBoot = (Get-CimInstance -ClassName 'Win32_OperatingSystem' -ErrorAction Stop).LastBootUpTime
            $dblUptimeHours = [math]::Round(((Get-Date) - $dtmBoot).TotalHours, 1)
        } catch {
            Write-RepairLog -Level 'Warning' -Message ('The last start time is not available: {0}' -f $_.Exception.Message)
        }

        $boolPending = $listReason.Count -gt 0
        $intCode = 0
        $strStatus = 'NoRebootPending'
        $strMessage = 'No restart is pending.'
        if ($boolPending) {
            $intCode = 1
            $strStatus = 'RebootPending'
            $strMessage = 'A restart is pending: ' + ($listReason -join '; ')
        }
        foreach ($strLine in $listRename) {
            Write-RepairLog -Message ('Pending file rename: {0}' -f $strLine)
        }
        Write-RepairLog -Message $strMessage

        [pscustomobject][ordered]@{
            ComputerName = $env:COMPUTERNAME
            Status = $strStatus
            ExitCode = $intCode
            Message = $strMessage
            RebootPending = $boolPending
            Reasons = $listReason.ToArray()
            PendingFileRename = $listRename.ToArray()
            ConfigMgrClient = $strConfigMgr
            LastBootTime = $dtmBoot
            UptimeHours = $dblUptimeHours
            LogPath = $hashLog.Path
        }
    }

    $hashSettings = @{
        IgnorePendingFileRename = [bool]$IgnorePendingFileRename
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
