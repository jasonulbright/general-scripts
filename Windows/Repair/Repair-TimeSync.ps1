<#
.SYNOPSIS
    Checks the Windows Time service and sets the correct time source for the role of the computer.

.DESCRIPTION
    Check:
        - The time source ('w32tm /query /source') and the Type and NtpServer values of
          the W32Time service.
        - The time difference to a reference ('w32tm /stripchart /samples:3 /dataonly').
          The reference is the current time source, or the domain on a domain member, or
          the first -NtpServer entry on a workgroup computer.
        - Group Policy W32Time settings (they override the local settings) and, on a domain
          controller, the Hyper-V time provider (VMICTimeProvider).

    Repair, by role (Win32_ComputerSystem.DomainRole):
        - Domain member or domain controller that is not the PDC emulator:
          'w32tm /config /syncfromflags:domhier /update'.
        - PDC emulator: only with -NtpServer. Sets a manual peer list with /reliable:yes.
          Without -NtpServer, the script stops, because the forest time comes from this
          server.
        - Workgroup computer: a manual peer list from -NtpServer (default
          time.windows.com,0x9).
    Then the script restarts W32Time and runs 'w32tm /resync /rediscover'. With -ReRegister,
    it first runs 'w32tm /unregister' and 'w32tm /register' to write the default service
    settings again.

    A repair runs when the time difference is more than -MaxOffsetSeconds, when the time
    is not known, when the source is the local clock, when a domain member does not use the
    domain hierarchy, or when -NtpServer or -ReRegister is given.

    With no -ComputerName, the script runs on this computer (ConfigMgr script, package or
    task sequence step under SYSTEM). With -ComputerName, it runs through PowerShell
    remoting (WinRM). A large time difference can stop Kerberos: connect with a local
    administrator account in -Credential.

    Exit codes:
        0  The time is correct, or the repair worked.
        1  A problem was found and not repaired (-ReportOnly or -WhatIf).
        2  The repair did not correct the time, or an error stopped the script.
        3  Not run: no administrator rights, or the PDC emulator has no -NtpServer.
        4  A remote computer did not answer (WinRM).

.PARAMETER ComputerName
    Computers to repair: a short name, NetBIOS name, FQDN or IP address. Accepts pipeline
    input. With no value, the script runs on this computer.

.PARAMETER Credential
    Credential for the remote connection.

.PARAMETER ThrottleLimit
    Most remote computers at the same time. Default: 32.

.PARAMETER NtpServer
    NTP peers for a workgroup computer or the PDC emulator, for example
    'time.windows.com,0x9' or 'pool.ntp.org,0x8'. A domain member or another domain
    controller does not use it.

.PARAMETER MaxOffsetSeconds
    Largest permitted time difference in seconds. Default: 2.

.PARAMETER ReRegister
    Unregister and register the W32Time service before the configuration.

.PARAMETER ReportOnly
    Check and change nothing.

.PARAMETER LogPath
    Log file on each target. Default: %windir%\CCM\Logs\RepairTimeSync.log when that folder
    exists, else %windir%\Logs\WindowsRepair\RepairTimeSync.log.

.EXAMPLE
    .\Repair-TimeSync.ps1 -ReportOnly -ComputerName (Get-Content .\servers.txt)

    Reports the time source and difference for a list of servers.

.EXAMPLE
    .\Repair-TimeSync.ps1 -ComputerName DC01 -NtpServer 'time.windows.com,0x9'

    Sets the external time source on the PDC emulator DC01.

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

    [string[]]$NtpServer,

    [ValidateRange(0.1, 3600)]
    [double]$MaxOffsetSeconds = 2,

    [switch]$ReRegister,

    [switch]$ReportOnly,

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
            Component = 'RepairTimeSync'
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

        function ConvertFrom-W32tmStripchart {
            # Data lines look like '10:15:02, +00.0123456s'. Error lines have 'error:'.
            param ([string[]]$Line)
            $listOffset = New-Object -TypeName 'System.Collections.Generic.List[double]'
            foreach ($strLine in $Line) {
                if ($strLine -match ',\s*([+-]\d+[.,]\d+)s\s*$') {
                    $listOffset.Add([double]::Parse($Matches[1].Replace(',', '.'), [System.Globalization.CultureInfo]::InvariantCulture))
                }
            }
            if ($listOffset.Count -eq 0) {
                return $null
            }
            $dblSum = 0
            foreach ($dblValue in $listOffset) {
                $dblSum += $dblValue
            }
            return [math]::Round($dblSum / $listOffset.Count, 4)
        }

        $strW32tm = Join-Path -Path $env:windir -ChildPath 'System32\w32tm.exe'
        $strParam = 'HKLM:\SYSTEM\CurrentControlSet\Services\W32Time\Parameters'

        function Get-TimeOffset {
            param ([string]$Reference)
            if ([string]::IsNullOrEmpty($Reference)) {
                return $null
            }
            $objRun = Invoke-RepairNative -FilePath $strW32tm -ArgumentList @('/stripchart', ('/computer:' + $Reference), '/samples:3', '/dataonly')
            return (ConvertFrom-W32tmStripchart -Line $objRun.Output)
        }

        function Get-TimeSource {
            $objRun = Invoke-RepairNative -FilePath $strW32tm -ArgumentList @('/query', '/source')
            return (($objRun.Output | Select-Object -First 1) -as [string]).Trim()
        }

        $objCs = Get-CimInstance -ClassName 'Win32_ComputerSystem'
        $intRole = [int]$objCs.DomainRole
        $arrRoleName = @('Standalone workstation', 'Member workstation', 'Standalone server', 'Member server', 'Domain controller', 'PDC emulator')
        $strRole = $arrRoleName[$intRole]
        $arrPeer = @($Settings.NtpServer | Where-Object -FilterScript { -not [string]::IsNullOrWhiteSpace($_) })
        $boolPeerGiven = $arrPeer.Count -gt 0
        $boolDomainHierarchy = @(1, 3, 4) -contains $intRole
        $boolPeerIgnored = $boolDomainHierarchy -and $boolPeerGiven
        if ($boolDomainHierarchy) {
            $arrPeer = @()
            $boolPeerGiven = $false
        }
        if ((-not $boolPeerGiven) -and ($intRole -le 2) -and ($intRole -ne 1)) {
            $arrPeer = @('time.windows.com,0x9')
        }

        $objParam = Get-ItemProperty -LiteralPath $strParam -ErrorAction SilentlyContinue
        $strType = [string]$objParam.Type
        $strSource = Get-TimeSource
        Write-RepairLog -Message ('Start: time check on {0}, role {1}, source "{2}", type {3}, NtpServer "{4}", WhatIf {5}.' -f $env:COMPUTERNAME, $strRole, $strSource, $strType, $objParam.NtpServer, $Settings.WhatIf)

        $listWarning = New-Object -TypeName 'System.Collections.Generic.List[string]'
        if ($boolPeerIgnored) {
            $listWarning.Add('-NtpServer is not used: this computer takes its time from the domain hierarchy.')
        }
        if (Test-Path -LiteralPath 'HKLM:\SOFTWARE\Policies\Microsoft\W32Time') {
            $listWarning.Add('Group Policy sets W32Time settings. They override the settings that this script writes.')
        }
        if ($intRole -ge 4) {
            $objVmic = Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Services\W32Time\TimeProviders\VMICTimeProvider' -Name 'Enabled' -ErrorAction SilentlyContinue
            if (($null -ne $objVmic) -and ([int]$objVmic.Enabled -eq 1)) {
                $listWarning.Add('The Hyper-V time provider (VMICTimeProvider) is on for this domain controller. A domain controller must not take its time from the host.')
            }
        }
        foreach ($strWarning in $listWarning) {
            Write-RepairLog -Level 'Warning' -Message $strWarning
        }

        $boolLocalClock = $strSource -match 'Local CMOS Clock|Free-running System Clock'
        $strReference = $strSource
        if ($boolLocalClock -or ($strSource -match 'VM IC Time') -or [string]::IsNullOrEmpty($strSource) -or ($strSource -match 'error|0x8')) {
            $strReference = ''
        }
        $strReference = ($strReference -replace ',0x[0-9a-fA-F]+$', '').Trim()
        if ([string]::IsNullOrEmpty($strReference)) {
            if (($intRole -eq 1) -or ($intRole -eq 3) -or ($intRole -eq 4)) {
                $strReference = $objCs.Domain
            } elseif ($arrPeer.Count -gt 0) {
                $strReference = ($arrPeer[0] -split ',')[0]
            }
        }
        $dblBefore = Get-TimeOffset -Reference $strReference
        Write-RepairLog -Message ('Time difference to {0}: {1} s' -f $strReference, $dblBefore)

        $objResult = [pscustomobject][ordered]@{
            ComputerName = $env:COMPUTERNAME
            Status = 'Healthy'
            ExitCode = 0
            Message = ''
            Role = $strRole
            SourceBefore = $strSource
            SourceAfter = $strSource
            Reference = $strReference
            OffsetBefore = $dblBefore
            OffsetAfter = $dblBefore
            Warnings = $listWarning.ToArray()
            LogPath = $hashLog.Path
        }

        $listReason = New-Object -TypeName 'System.Collections.Generic.List[string]'
        if ($null -eq $dblBefore) {
            $listReason.Add('the time difference is not known')
        } elseif ([math]::Abs($dblBefore) -gt $Settings.MaxOffsetSeconds) {
            $listReason.Add(('the time difference is {0} s' -f $dblBefore))
        }
        if ($boolLocalClock) {
            $listReason.Add('the source is the local clock')
        }
        if ((($intRole -eq 1) -or ($intRole -eq 3) -or ($intRole -eq 4)) -and ($strType -ne 'NT5DS')) {
            $listReason.Add(('the type is {0}, not NT5DS' -f $strType))
        }
        if ($boolPeerGiven) {
            $listReason.Add('-NtpServer was given')
        }
        if ($Settings.ReRegister) {
            $listReason.Add('-ReRegister was given')
        }
        if ($listReason.Count -eq 0) {
            $objResult.Message = ('The time is correct: source {0}, difference {1} s.' -f $strSource, $dblBefore)
            Write-RepairLog -Message $objResult.Message
            return $objResult
        }
        if ($Settings.ReportOnly -or $Settings.WhatIf) {
            $objResult.Status = 'ProblemFound'
            $objResult.ExitCode = 1
            $objResult.Message = ('A repair is necessary: {0}. Nothing was changed.' -f ($listReason -join '; '))
            if ($Settings.WhatIf) {
                $objResult.Message = 'What if: configure W32Time for the role ' + $strRole + ', restart it and resync. ' + $objResult.Message
            }
            Write-RepairLog -Message $objResult.Message
            return $objResult
        }
        if (-not (Test-RepairAdmin)) {
            $objResult.Status = 'NotRun'
            $objResult.ExitCode = 3
            $objResult.Message = 'The time repair needs administrator rights.'
            Write-RepairLog -Level 'Error' -Message $objResult.Message
            return $objResult
        }
        if (($intRole -eq 5) -and (-not $boolPeerGiven)) {
            $objResult.Status = 'NotRun'
            $objResult.ExitCode = 3
            $objResult.Message = ('{0} is the PDC emulator. Give -NtpServer with a reliable external source. Problem: {1}.' -f $env:COMPUTERNAME, ($listReason -join '; '))
            Write-RepairLog -Level 'Warning' -Message $objResult.Message
            return $objResult
        }

        if ($Settings.ReRegister) {
            Stop-Service -Name 'w32time' -Force -ErrorAction SilentlyContinue
            $objRun = Invoke-RepairNative -FilePath $strW32tm -ArgumentList @('/unregister')
            Write-RepairLog -Message ('w32tm /unregister exit code {0}.' -f $objRun.ExitCode)
            $objRun = Invoke-RepairNative -FilePath $strW32tm -ArgumentList @('/register')
            Write-RepairLog -Message ('w32tm /register exit code {0}.' -f $objRun.ExitCode)
            Start-Service -Name 'w32time' -ErrorAction SilentlyContinue
        }
        $objW32Service = Get-CimInstance -ClassName 'Win32_Service' -Filter "Name='w32time'"
        if ($objW32Service.StartMode -eq 'Disabled') {
            [void](Invoke-RepairNative -FilePath (Join-Path -Path $env:windir -ChildPath 'System32\sc.exe') -ArgumentList @('config', 'w32time', 'start=', 'auto'))
            Write-RepairLog -Message 'W32Time was disabled. It is now set to automatic.'
        }
        if ((Get-Service -Name 'w32time').Status -ne 'Running') {
            Start-Service -Name 'w32time' -ErrorAction SilentlyContinue
        }

        if ($boolDomainHierarchy) {
            $arrConfig = @('/config', '/syncfromflags:domhier', '/update')
        } elseif ($intRole -eq 5) {
            $arrConfig = @('/config', ('/manualpeerlist:' + ($arrPeer -join ' ')), '/syncfromflags:manual', '/reliable:yes', '/update')
        } else {
            $arrConfig = @('/config', ('/manualpeerlist:' + ($arrPeer -join ' ')), '/syncfromflags:manual', '/update')
        }
        $objRun = Invoke-RepairNative -FilePath $strW32tm -ArgumentList $arrConfig
        Write-RepairLog -Message ('w32tm {0} exit code {1}: {2}' -f ($arrConfig -join ' '), $objRun.ExitCode, ($objRun.Output -join ' '))
        try {
            Restart-Service -Name 'w32time' -Force -ErrorAction Stop
        } catch {
            Write-RepairLog -Level 'Error' -Message ('W32Time did not restart: {0}' -f $_.Exception.Message)
        }
        Start-Sleep -Seconds 3
        $objRun = Invoke-RepairNative -FilePath $strW32tm -ArgumentList @('/resync', '/rediscover')
        Write-RepairLog -Message ('w32tm /resync /rediscover exit code {0}: {1}' -f $objRun.ExitCode, ($objRun.Output -join ' '))
        # The service corrects the clock some seconds after the resync; a virtual machine
        # that takes its time from the host can need 20 seconds. Check for up to 60 seconds.
        for ($intTry = 0; $intTry -lt 12; $intTry++) {
            Start-Sleep -Seconds 5
            $strAfter = Get-TimeSource
            $strReferenceAfter = ($strAfter -replace ',0x[0-9a-fA-F]+$', '').Trim()
            if ([string]::IsNullOrEmpty($strReferenceAfter) -or ($strAfter -match 'Local CMOS Clock|Free-running System Clock|VM IC Time|error')) {
                $strReferenceAfter = $strReference
            }
            $dblAfter = Get-TimeOffset -Reference $strReferenceAfter
            if (($null -ne $dblAfter) -and ([math]::Abs($dblAfter) -le $Settings.MaxOffsetSeconds)) { break }
        }
        $objResult.SourceAfter = $strAfter
        $objResult.OffsetAfter = $dblAfter
        Write-RepairLog -Message ('After the repair: source {0}, difference to {1}: {2} s' -f $strAfter, $strReferenceAfter, $dblAfter)
        if (($null -ne $dblAfter) -and ([math]::Abs($dblAfter) -le $Settings.MaxOffsetSeconds) -and ($strAfter -notmatch 'Local CMOS Clock|Free-running System Clock')) {
            $objResult.Status = 'Repaired'
            $objResult.Message = ('The time is correct: source {0}, difference {1} s.' -f $strAfter, $dblAfter)
            Write-RepairLog -Message $objResult.Message
        } else {
            $objResult.Status = 'RepairFailed'
            $objResult.ExitCode = 2
            $objResult.Message = ('The time is still not correct: source {0}, difference {1} s. A very large difference can be more than the service corrects in one step (MaxPosPhaseCorrection and MaxNegPhaseCorrection).' -f $strAfter, $dblAfter)
            Write-RepairLog -Level 'Error' -Message $objResult.Message
        }
        return $objResult
    }

    $hashSettings = @{
        NtpServer = $NtpServer
        MaxOffsetSeconds = $MaxOffsetSeconds
        ReRegister = [bool]$ReRegister
        ReportOnly = [bool]$ReportOnly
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
