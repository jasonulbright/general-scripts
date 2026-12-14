<#
.SYNOPSIS
    Checks the secure channel between a computer and its domain, and repairs it.

.DESCRIPTION
    A broken secure channel gives "The trust relationship between this workstation and the
    primary domain failed" at sign-in, and Group Policy and Kerberos stop working.

    Check (always):
        - 'nltest /sc_query:<domain>' gives the domain controller and the status.
        - Test-ComputerSecureChannel, where it exists (Windows PowerShell 5.1).
        - nltest /sc_verify, which also finds a computer account password that AD no longer accepts.

    Repair (only with -Repair), in this order:
        1. 'nltest /sc_reset:<domain>' (or <domain>\<DC> with -Server). This finds a new
           domain controller and makes the channel again. It needs no credential, so it works
           as a ConfigMgr script under SYSTEM.
        2. When the channel is still broken and -DomainCredential is given:
           Test-ComputerSecureChannel -Repair, which sets a new computer account password.
    The domain controller before and after goes to the log.

    When the channel is broken, a domain account cannot connect to the computer. Use
    -Credential with a local administrator account (COMPUTER\Administrator) for -ComputerName.
    A time difference of more than 5 minutes to the domain controller also stops Kerberos.
    Run Repair-TimeSync.ps1 first when the time is wrong.

    Exit codes:
        0  The secure channel works, or the repair worked.
        1  The secure channel is broken and was not repaired (no -Repair, or -WhatIf).
        2  The repair failed, or an error stopped the script.
        3  Not run: the computer is not a domain member, or no administrator rights.
        4  A remote computer did not answer (WinRM).

.PARAMETER ComputerName
    Computers to check: a short name, NetBIOS name, FQDN or IP address. Accepts pipeline
    input. With no value, the script runs on this computer.

.PARAMETER Credential
    Credential for the remote connection. Use a local administrator account when the trust
    is broken.

.PARAMETER ThrottleLimit
    Most remote computers at the same time. Default: 32.

.PARAMETER Repair
    Repair a broken secure channel.

.PARAMETER Server
    Domain controller to use for the reset and the repair (short name or FQDN).

.PARAMETER DomainCredential
    Domain account with the right to reset the computer account. Used for step 2 only.

.PARAMETER LogPath
    Log file on each target. Default: %windir%\CCM\Logs\RepairDomainSecureChannel.log when
    that folder exists, else %windir%\Logs\WindowsRepair\RepairDomainSecureChannel.log.

.EXAMPLE
    .\Repair-DomainSecureChannel.ps1

    Checks the secure channel of this computer.

.EXAMPLE
    .\Repair-DomainSecureChannel.ps1 -ComputerName PC01 -Credential PC01\Administrator -Repair -DomainCredential CONTOSO\HelpDesk

    Repairs PC01. The connection uses the local administrator account.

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

    [switch]$Repair,

    [string]$Server,

    [System.Management.Automation.PSCredential]$DomainCredential,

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
            Component = 'RepairDomainSecureChannel'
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

        function ConvertFrom-NltestScQuery {
            param ([string[]]$Line)
            $strDc = ''
            $intStatus = -1
            $strStatusName = ''
            foreach ($strLine in $Line) {
                if ($strLine -match 'Trusted DC Name\s+\\\\(\S+)') {
                    $strDc = $Matches[1]
                } elseif ($strLine -match 'Trusted DC Connection Status Status\s*=\s*(\d+)\s+0x[0-9a-fA-F]+\s+(\S+)') {
                    $intStatus = [int]$Matches[1]
                    $strStatusName = $Matches[2]
                } elseif (($intStatus -lt 0) -and ($strLine -match 'Status\s*=\s*(\d+)\s+0x[0-9a-fA-F]+\s+(\S+)')) {
                    $intStatus = [int]$Matches[1]
                    $strStatusName = $Matches[2]
                }
            }
            [pscustomobject]@{
                DomainController = $strDc
                Status = $intStatus
                StatusName = $strStatusName
                Healthy = ($intStatus -eq 0)
            }
        }

        $strNltest = Join-Path -Path $env:windir -ChildPath 'System32\nltest.exe'

        # sc_query and Test-ComputerSecureChannel can report a good channel after the computer
        # account password was reset in AD. sc_verify reports that mismatch.
        function Test-TrustVerify {
            param ([string]$Domain, [object]$Query)
            $objVerify = Invoke-RepairNative -FilePath $strNltest -ArgumentList @(('/sc_verify:' + $Domain))
            foreach ($strLine in $objVerify.Output) {
                if ($strLine -match 'Trust Verification Status\s*=\s*(\d+)\s+0x[0-9a-fA-F]+\s+(\S+)') {
                    Write-RepairLog -Message ('sc_verify: status {0} {1}' -f $Matches[1], $Matches[2])
                    if ([int]$Matches[1] -eq 0) { return $true }
                    $Query.Status = [int]$Matches[1]
                    $Query.StatusName = $Matches[2]
                    return $false
                }
            }
            # No status line (for example no administrator rights): keep the result of the other checks.
            return $true
        }
        $objResult = [pscustomobject][ordered]@{
            ComputerName = $env:COMPUTERNAME
            Status = ''
            ExitCode = 0
            Message = ''
            Domain = ''
            DomainControllerBefore = ''
            DomainControllerAfter = ''
            ChannelStatus = ''
            LogPath = $hashLog.Path
        }
        $objCs = Get-CimInstance -ClassName 'Win32_ComputerSystem'
        if (-not $objCs.PartOfDomain) {
            $objResult.Status = 'NotRun'
            $objResult.ExitCode = 3
            $objResult.Message = ('{0} is not a domain member.' -f $env:COMPUTERNAME)
            Write-RepairLog -Message $objResult.Message
            return $objResult
        }
        # A domain controller (role 4 or 5) has no secure channel to a controller of its
        # own domain, and a reset of its machine account password can break replication.
        if (@(4, 5) -contains [int]$objCs.DomainRole) {
            $objResult.Status = 'NotRun'
            $objResult.ExitCode = 3
            $objResult.Message = ('{0} is a domain controller. It has no secure channel to check.' -f $env:COMPUTERNAME)
            Write-RepairLog -Message $objResult.Message
            return $objResult
        }
        $strDomain = $objCs.Domain
        $objResult.Domain = $strDomain
        Write-RepairLog -Message ('Start: secure channel check on {0}, domain {1}, repair {2}, WhatIf {3}.' -f $env:COMPUTERNAME, $strDomain, $Settings.Repair, $Settings.WhatIf)

        $objRun = Invoke-RepairNative -FilePath $strNltest -ArgumentList @(('/sc_query:' + $strDomain))
        $objQuery = ConvertFrom-NltestScQuery -Line $objRun.Output
        $objResult.DomainControllerBefore = $objQuery.DomainController
        $objResult.ChannelStatus = ('{0} {1}' -f $objQuery.Status, $objQuery.StatusName)
        Write-RepairLog -Message ('sc_query: DC {0}, status {1} {2}' -f $objQuery.DomainController, $objQuery.Status, $objQuery.StatusName)
        $boolHealthy = $objQuery.Healthy
        if ($boolHealthy -and (Get-Command -Name 'Test-ComputerSecureChannel' -ErrorAction SilentlyContinue)) {
            try {
                $boolHealthy = [bool](Test-ComputerSecureChannel -ErrorAction Stop -WhatIf:$false -Confirm:$false)
                Write-RepairLog -Message ('Test-ComputerSecureChannel: {0}' -f $boolHealthy)
            } catch {
                Write-RepairLog -Level 'Warning' -Message ('Test-ComputerSecureChannel failed: {0}' -f $_.Exception.Message)
            }
        }
        if ($boolHealthy) {
            $boolHealthy = Test-TrustVerify -Domain $strDomain -Query $objQuery
        }
        if ($boolHealthy) {
            $objResult.Status = 'Healthy'
            $objResult.DomainControllerAfter = $objQuery.DomainController
            $objResult.Message = ('The secure channel to {0} works (DC {1}).' -f $strDomain, $objQuery.DomainController)
            Write-RepairLog -Message $objResult.Message
            return $objResult
        }
        if ((-not $Settings.Repair) -or $Settings.WhatIf) {
            $objResult.Status = 'Broken'
            $objResult.ExitCode = 1
            $objResult.Message = ('The secure channel to {0} is broken: {1} {2}.' -f $strDomain, $objQuery.Status, $objQuery.StatusName)
            if ($Settings.WhatIf) {
                $objResult.Message = 'What if: nltest /sc_reset, then Test-ComputerSecureChannel -Repair when a domain credential is given. ' + $objResult.Message
            } else {
                $objResult.Message += ' Use -Repair.'
            }
            Write-RepairLog -Level 'Warning' -Message $objResult.Message
            return $objResult
        }
        if (-not (Test-RepairAdmin)) {
            $objResult.Status = 'NotRun'
            $objResult.ExitCode = 3
            $objResult.Message = 'The repair needs administrator rights.'
            Write-RepairLog -Level 'Error' -Message $objResult.Message
            return $objResult
        }

        $strResetTarget = $strDomain
        if (-not [string]::IsNullOrEmpty($Settings.Server)) {
            $strResetTarget = $strDomain + '\' + $Settings.Server
        }
        $objReset = Invoke-RepairNative -FilePath $strNltest -ArgumentList @(('/sc_reset:' + $strResetTarget))
        Write-RepairLog -Message ('sc_reset:{0} exit code {1}: {2}' -f $strResetTarget, $objReset.ExitCode, ($objReset.Output -join ' '))
        $objRun = Invoke-RepairNative -FilePath $strNltest -ArgumentList @(('/sc_query:' + $strDomain))
        $objQuery = ConvertFrom-NltestScQuery -Line $objRun.Output
        $boolHealthy = $objQuery.Healthy -and (Test-TrustVerify -Domain $strDomain -Query $objQuery)
        $strStep = 'nltest /sc_reset'

        if ((-not $boolHealthy) -and ($null -ne $Settings.DomainCredential)) {
            if (Get-Command -Name 'Test-ComputerSecureChannel' -ErrorAction SilentlyContinue) {
                $hashRepair = @{
                    Repair = $true
                    Credential = $Settings.DomainCredential
                    ErrorAction = 'Stop'
                }
                if (-not [string]::IsNullOrEmpty($Settings.Server)) {
                    $hashRepair['Server'] = $Settings.Server
                }
                try {
                    $boolHealthy = [bool](Test-ComputerSecureChannel @hashRepair)
                    $strStep = 'Test-ComputerSecureChannel -Repair'
                    Write-RepairLog -Message ('Test-ComputerSecureChannel -Repair: {0}' -f $boolHealthy)
                } catch {
                    Write-RepairLog -Level 'Error' -Message ('Test-ComputerSecureChannel -Repair failed: {0}' -f $_.Exception.Message)
                }
                $objRun = Invoke-RepairNative -FilePath $strNltest -ArgumentList @(('/sc_query:' + $strDomain))
                $objQuery = ConvertFrom-NltestScQuery -Line $objRun.Output
                if ($boolHealthy) {
                    $boolHealthy = Test-TrustVerify -Domain $strDomain -Query $objQuery
                }
            } else {
                Write-RepairLog -Level 'Warning' -Message 'Test-ComputerSecureChannel is not in this PowerShell. Run the script in Windows PowerShell 5.1.'
            }
        }

        $objResult.DomainControllerAfter = $objQuery.DomainController
        $objResult.ChannelStatus = ('{0} {1}' -f $objQuery.Status, $objQuery.StatusName)
        Write-RepairLog -Message ('After the repair: DC {0}, status {1} {2}' -f $objQuery.DomainController, $objQuery.Status, $objQuery.StatusName)
        if ($boolHealthy) {
            $objResult.Status = 'Repaired'
            $objResult.Message = ('The secure channel to {0} works again ({1}, DC {2}).' -f $strDomain, $strStep, $objQuery.DomainController)
            Write-RepairLog -Message $objResult.Message
        } else {
            $objResult.Status = 'RepairFailed'
            $objResult.ExitCode = 2
            $objResult.Message = ('The secure channel to {0} is still broken: {1} {2}.' -f $strDomain, $objQuery.Status, $objQuery.StatusName)
            if ($null -eq $Settings.DomainCredential) {
                $objResult.Message += ' Give -DomainCredential to set a new computer account password.'
            }
            Write-RepairLog -Level 'Error' -Message $objResult.Message
        }
        return $objResult
    }

    $hashSettings = @{
        Repair = [bool]$Repair
        Server = $Server
        DomainCredential = $DomainCredential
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
