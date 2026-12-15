<#
.SYNOPSIS
    Resets the Windows Update client: services, BITS queue, SoftwareDistribution and catroot2.

.DESCRIPTION
    Uses the reset procedure from Microsoft Learn ("Troubleshoot software update scan
    failures", "Reset Windows Update components manually"):
        1. Removes all BITS jobs. ConfigMgr client downloads that were in progress start again.
        2. Stops the BITS, Windows Update (wuauserv) and Cryptographic (cryptsvc) services.
        3. Deletes %ALLUSERSPROFILE%\Microsoft\Network\Downloader\qmgr*.dat.
        4. Renames %windir%\SoftwareDistribution and %windir%\System32\catroot2 to
           <name>.wureset-<time>. Older copies from this script are deleted first.
        5. With -ResetServiceSecurity, sets the BITS and wuauserv security descriptors to the
           Windows defaults. Use this only when the services do not start.
        6. Starts the services again with their old start types.
        7. On a ConfigMgr client, starts a software update scan.

    The script does not run while the Windows Modules Installer (TiWorker.exe) is active,
    because an update installation is in progress. Use -Force to run anyway.

    With no -ComputerName, the script runs on this computer (ConfigMgr script, package or
    task sequence step under SYSTEM). With -ComputerName, it runs through PowerShell
    remoting (WinRM).

    Exit codes:
        0  The reset finished.
        1  -WhatIf: nothing was changed.
        2  The reset failed (a service did not stop or start, or a folder did not rename).
        3  Not run: no administrator rights, or an update installation is in progress.
        4  A remote computer did not answer (WinRM).

.PARAMETER ComputerName
    Computers to reset: a short name, NetBIOS name, FQDN or IP address. Accepts pipeline
    input. With no value, the script runs on this computer.

.PARAMETER Credential
    Credential for the remote connection.

.PARAMETER ThrottleLimit
    Most remote computers at the same time. Default: 32.

.PARAMETER ResetServiceSecurity
    Also set the BITS and wuauserv security descriptors to the Windows defaults.

.PARAMETER KeepBitsJobs
    Do not remove the BITS jobs.

.PARAMETER Force
    Run while TiWorker.exe is active.

.PARAMETER SkipConfigMgrTrigger
    Do not start a ConfigMgr software update scan after the reset.

.PARAMETER LogPath
    Log file on each target. Default: %windir%\CCM\Logs\ResetWindowsUpdateComponents.log
    when that folder exists, else %windir%\Logs\WindowsRepair\ResetWindowsUpdateComponents.log.

.EXAMPLE
    .\Reset-WindowsUpdateComponents.ps1 -WhatIf

    Shows what the reset does on this computer.

.EXAMPLE
    .\Reset-WindowsUpdateComponents.ps1 -ComputerName SRV01.contoso.com -ResetServiceSecurity

    Resets the Windows Update client and the service security on one server.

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

    [switch]$ResetServiceSecurity,

    [switch]$KeepBitsJobs,

    [switch]$Force,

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
            Component = 'ResetWindowsUpdateComponents'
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

        function Stop-RepairService {
            param ([string]$Name)
            for ($intTry = 1; $intTry -le 3; $intTry++) {
                $objService = Get-Service -Name $Name -ErrorAction SilentlyContinue
                if (($null -eq $objService) -or ($objService.Status -eq 'Stopped')) {
                    return $true
                }
                try {
                    Stop-Service -Name $Name -Force -ErrorAction Stop
                    (Get-Service -Name $Name).WaitForStatus('Stopped', [TimeSpan]::FromSeconds(30))
                    return $true
                } catch {
                    Write-RepairLog -Level 'Warning' -Message ('Try {0}: service {1} did not stop: {2}' -f $intTry, $Name, $_.Exception.Message)
                    Start-Sleep -Seconds 5
                }
            }
            return $false
        }

        $strCode = 'ResetWindowsUpdateComponents'
        $arrService = @('bits', 'wuauserv', 'cryptsvc')
        Write-RepairLog -Message ('Start: {0} on {1}, service security {2}, WhatIf {3}.' -f $strCode, $env:COMPUTERNAME, $Settings.ResetServiceSecurity, $Settings.WhatIf)
        $objResult = [pscustomobject][ordered]@{
            ComputerName = $env:COMPUTERNAME
            Status = 'Reset'
            ExitCode = 0
            Message = ''
            RenamedFolders = @()
            BitsJobsRemoved = 0
            LogPath = $hashLog.Path
        }

        if (-not (Test-RepairAdmin)) {
            $objResult.Status = 'NotRun'
            $objResult.ExitCode = 3
            $objResult.Message = 'The reset needs administrator rights.'
            Write-RepairLog -Level 'Error' -Message $objResult.Message
            return $objResult
        }
        if ((-not $Settings.Force) -and (@(Get-Process -Name 'TiWorker' -ErrorAction SilentlyContinue).Count -gt 0)) {
            $objResult.Status = 'NotRun'
            $objResult.ExitCode = 3
            $objResult.Message = 'TiWorker.exe is active, so an update installation is in progress. Run again later or use -Force.'
            Write-RepairLog -Level 'Warning' -Message $objResult.Message
            return $objResult
        }

        $strStamp = (Get-Date).ToString('yyyyMMdd-HHmmss')
        $arrFolder = @(
            (Join-Path -Path $env:windir -ChildPath 'SoftwareDistribution'),
            (Join-Path -Path $env:windir -ChildPath 'System32\catroot2')
        )
        $strQmgr = Join-Path -Path $env:ProgramData -ChildPath 'Microsoft\Network\Downloader'

        if ($Settings.WhatIf) {
            $intJobs = 0
            try {
                $intJobs = @(Get-BitsTransfer -AllUsers -ErrorAction Stop).Count
            } catch {
                $intJobs = 0
            }
            $objResult.Status = 'WhatIf'
            $objResult.ExitCode = 1
            $objResult.Message = ('What if: remove {0} BITS job(s), stop {1}, delete {2}\qmgr*.dat, rename {3}' -f $intJobs, ($arrService -join ', '), $strQmgr, ($arrFolder -join ' and '))
            if ($Settings.ResetServiceSecurity) {
                $objResult.Message += ', reset the bits and wuauserv security descriptors'
            }
            $objResult.Message += ', start the services.'
            Write-RepairLog -Message $objResult.Message
            return $objResult
        }

        $hashStartType = @{}
        foreach ($strName in $arrService) {
            $objCim = Get-CimInstance -ClassName 'Win32_Service' -Filter ("Name='{0}'" -f $strName) -ErrorAction SilentlyContinue
            if ($null -ne $objCim) {
                $hashStartType[$strName] = $objCim.StartMode
            }
        }

        $listProblem = New-Object -TypeName 'System.Collections.Generic.List[string]'
        if (-not $Settings.KeepBitsJobs) {
            try {
                $arrJobs = @(Get-BitsTransfer -AllUsers -ErrorAction Stop)
                $arrJobs | Remove-BitsTransfer -ErrorAction Stop
                $objResult.BitsJobsRemoved = $arrJobs.Count
                Write-RepairLog -Message ('Removed {0} BITS job(s).' -f $arrJobs.Count)
            } catch {
                Write-RepairLog -Level 'Warning' -Message ('Get-BitsTransfer did not work ({0}). Trying bitsadmin /reset /allusers.' -f $_.Exception.Message)
                $objRun = Invoke-RepairNative -FilePath (Join-Path -Path $env:windir -ChildPath 'System32\bitsadmin.exe') -ArgumentList @('/reset', '/allusers')
                Write-RepairLog -Message ('bitsadmin exit code {0}.' -f $objRun.ExitCode)
            }
        }

        foreach ($strName in $arrService) {
            if (Stop-RepairService -Name $strName) {
                Write-RepairLog -Message ('Service {0} is stopped.' -f $strName)
            } else {
                $listProblem.Add(('Service {0} did not stop.' -f $strName))
            }
        }
        if ($listProblem.Count -gt 0) {
            foreach ($strName in $arrService) {
                Start-Service -Name $strName -ErrorAction SilentlyContinue
            }
            $objResult.Status = 'Failed'
            $objResult.ExitCode = 2
            $objResult.Message = ($listProblem -join ' ') + ' Nothing was deleted or renamed.'
            Write-RepairLog -Level 'Error' -Message $objResult.Message
            return $objResult
        }

        foreach ($objFile in @(Get-ChildItem -Path $strQmgr -Filter 'qmgr*.dat' -Force -ErrorAction SilentlyContinue)) {
            try {
                Remove-Item -LiteralPath $objFile.FullName -Force -ErrorAction Stop
                Write-RepairLog -Message ('Deleted {0}.' -f $objFile.FullName)
            } catch {
                $listProblem.Add(('{0} was not deleted: {1}' -f $objFile.FullName, $_.Exception.Message))
            }
        }

        $listRenamed = New-Object -TypeName 'System.Collections.Generic.List[string]'
        foreach ($strFolder in $arrFolder) {
            $strParent = Split-Path -Path $strFolder -Parent
            $strLeaf = Split-Path -Path $strFolder -Leaf
            foreach ($objOld in @(Get-ChildItem -LiteralPath $strParent -Directory -Force -ErrorAction SilentlyContinue | Where-Object -FilterScript { $_.Name -like ($strLeaf + '.wureset-*') })) {
                try {
                    Remove-Item -LiteralPath $objOld.FullName -Recurse -Force -ErrorAction Stop
                    Write-RepairLog -Message ('Deleted the old copy {0}.' -f $objOld.FullName)
                } catch {
                    Write-RepairLog -Level 'Warning' -Message ('The old copy {0} was not deleted: {1}' -f $objOld.FullName, $_.Exception.Message)
                }
            }
            if (-not (Test-Path -LiteralPath $strFolder)) {
                continue
            }
            $strNewName = $strLeaf + '.wureset-' + $strStamp
            try {
                Rename-Item -LiteralPath $strFolder -NewName $strNewName -ErrorAction Stop
                $listRenamed.Add((Join-Path -Path $strParent -ChildPath $strNewName))
                Write-RepairLog -Message ('Renamed {0} to {1}.' -f $strFolder, $strNewName)
            } catch {
                $listProblem.Add(('{0} was not renamed: {1}' -f $strFolder, $_.Exception.Message))
            }
        }
        $objResult.RenamedFolders = $listRenamed.ToArray()

        if ($Settings.ResetServiceSecurity) {
            $strSc = Join-Path -Path $env:windir -ChildPath 'System32\sc.exe'
            $hashSddl = [ordered]@{
                bits = 'D:(A;CI;CCDCLCSWRPWPDTLOCRSDRCWDWO;;;SY)(A;;CCDCLCSWRPWPDTLOCRSDRCWDWO;;;BA)(A;;CCLCSWLOCRRC;;;IU)(A;;CCLCSWLOCRRC;;;SU)'
                wuauserv = 'D:(A;;CCLCSWRPLORC;;;AU)(A;;CCDCLCSWRPWPDTLOCRSDRCWDWO;;;BA)(A;;CCDCLCSWRPWPDTLOCRSDRCWDWO;;;SY)'
            }
            foreach ($strName in $hashSddl.Keys) {
                $objRun = Invoke-RepairNative -FilePath $strSc -ArgumentList @('sdset', $strName, $hashSddl[$strName])
                if ($objRun.ExitCode -eq 0) {
                    Write-RepairLog -Message ('Security descriptor of {0} set to the default.' -f $strName)
                } else {
                    $listProblem.Add(('sc sdset {0} returned {1}: {2}' -f $strName, $objRun.ExitCode, ($objRun.Output -join ' ')))
                }
            }
        }

        foreach ($strName in @('cryptsvc', 'bits', 'wuauserv')) {
            if ($hashStartType[$strName] -eq 'Disabled') {
                Write-RepairLog -Level 'Warning' -Message ('Service {0} is disabled. It stays disabled.' -f $strName)
                continue
            }
            try {
                Start-Service -Name $strName -ErrorAction Stop
                Write-RepairLog -Message ('Service {0} started.' -f $strName)
            } catch {
                if (($strName -eq 'bits') -or ($strName -eq 'cryptsvc')) {
                    $listProblem.Add(('Service {0} did not start: {1}' -f $strName, $_.Exception.Message))
                } else {
                    Write-RepairLog -Level 'Warning' -Message ('Service {0} did not start now ({1}). It is a trigger-start service, so it starts on demand.' -f $strName, $_.Exception.Message)
                }
            }
        }

        if ((-not $Settings.SkipConfigMgrTrigger) -and (Test-Path -LiteralPath (Join-Path -Path $env:windir -ChildPath 'CCM\CcmExec.exe'))) {
            foreach ($strSchedule in @('{00000000-0000-0000-0000-000000000113}', '{00000000-0000-0000-0000-000000000108}')) {
                try {
                    [void](Invoke-CimMethod -Namespace 'root\ccm' -ClassName 'SMS_Client' -MethodName 'TriggerSchedule' -Arguments @{ sScheduleID = $strSchedule } -ErrorAction Stop)
                    Write-RepairLog -Message ('ConfigMgr schedule {0} started.' -f $strSchedule)
                } catch {
                    Write-RepairLog -Level 'Warning' -Message ('ConfigMgr schedule {0} did not start: {1}' -f $strSchedule, $_.Exception.Message)
                }
            }
        }

        if ($listProblem.Count -gt 0) {
            $objResult.Status = 'Failed'
            $objResult.ExitCode = 2
            $objResult.Message = 'The reset is not complete: ' + ($listProblem -join ' ')
            Write-RepairLog -Level 'Error' -Message $objResult.Message
        } else {
            $objResult.Message = ('The Windows Update client was reset. Renamed: {0}.' -f ($listRenamed -join ', '))
            Write-RepairLog -Message $objResult.Message
        }
        return $objResult
    }

    $hashSettings = @{
        ResetServiceSecurity = [bool]$ResetServiceSecurity
        KeepBitsJobs = [bool]$KeepBitsJobs
        Force = [bool]$Force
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
