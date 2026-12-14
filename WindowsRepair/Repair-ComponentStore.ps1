<#
.SYNOPSIS
    Repairs the Windows component store with DISM, then the system files with SFC.

.DESCRIPTION
    Runs the steps that Microsoft Learn gives for Windows image repair:
        1. DISM /Online /Cleanup-Image /CheckHealth (fast, reads the stored state).
        2. DISM /Online /Cleanup-Image /RestoreHealth, with a repair source when -Source is
           given. With -ScanOnly: /ScanHealth instead, and no repair.
        3. sfc /scannow (not with -ScanOnly or -SkipSfc). The result comes from the [SR]
           lines that SFC writes to %windir%\Logs\CBS\CBS.log during this run.

    -Source accepts:
        - A WIM or ESD file (for example D:\sources\install.wim).
        - An ISO file. The script mounts it, uses sources\install.wim or install.esd, and
          dismounts it at the end.
        - A folder that contains sources\install.wim or install.esd (an extracted ISO).
        - Any other folder: used as is (for example a mounted image's Windows folder).
    For a WIM or ESD, the script uses the image index whose EditionId is the same as the
    EditionID of the running Windows, unless -SourceIndex is given. It writes a warning when
    the build of the image is not the build of the running Windows. DISM error 0x800f081f
    means the files were not found in the source: use a source of the same build.

    A source on a network share does not work through -ComputerName, because the remote
    session cannot pass the credential to the share. Copy the source to the target first.

    With no -ComputerName, the script runs on this computer (ConfigMgr script, package or
    task sequence step under SYSTEM). With -ComputerName, it runs through PowerShell
    remoting (WinRM).

    Exit codes:
        0     The component store and the system files are good, or the repair worked.
        1     -ScanOnly or -WhatIf found corruption, and nothing was changed.
        2     The repair failed, or an error stopped the script.
        3     Not run: no administrator rights, or the source was not found.
        4     A remote computer did not answer (WinRM).
        3010  The repair worked. A restart is necessary to complete it.

.PARAMETER ComputerName
    Computers to repair: a short name, NetBIOS name, FQDN or IP address. Accepts pipeline
    input. With no value, the script runs on this computer.

.PARAMETER Credential
    Credential for the remote connection.

.PARAMETER ThrottleLimit
    Most remote computers at the same time. Default: 32.

.PARAMETER Source
    Repair source on the target: a WIM, ESD or ISO file, or a folder.

.PARAMETER SourceIndex
    Image index in the WIM or ESD. Default: the index with the same edition as the
    running Windows.

.PARAMETER LimitAccess
    Do not use Windows Update as a repair source.

.PARAMETER ScanOnly
    Run /ScanHealth only. Change nothing.

.PARAMETER SkipSfc
    Do not run sfc /scannow after DISM.

.PARAMETER LogPath
    Log file on each target. Default: %windir%\CCM\Logs\RepairComponentStore.log when that
    folder exists, else %windir%\Logs\WindowsRepair\RepairComponentStore.log.

.EXAMPLE
    .\Repair-ComponentStore.ps1

    Repairs this computer with Windows Update as the source.

.EXAMPLE
    .\Repair-ComponentStore.ps1 -ComputerName SRV01 -Source 'C:\Temp\Server2025.iso' -LimitAccess

    Repairs SRV01 from an ISO file that is already on SRV01, without Windows Update.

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

    [string]$Source,

    [ValidateRange(1, 64)]
    [int]$SourceIndex,

    [switch]$LimitAccess,

    [switch]$ScanOnly,

    [switch]$SkipSfc,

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
            Component = 'RepairComponentStore'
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

        function Get-SfcResultFromCbs {
            # CBS.log lines start with 'yyyy-MM-dd HH:mm:ss, '. SFC writes its own lines with '[SR]'.
            param (
                [string[]]$Line,
                [datetime]$Since
            )
            $intRepaired = 0
            $intCannot = 0
            $intLines = 0
            foreach ($strLine in $Line) {
                if ($strLine -notmatch '\[SR\]') {
                    continue
                }
                if ($strLine -match '^(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}),') {
                    $dtmLine = [datetime]::ParseExact($Matches[1], 'yyyy-MM-dd HH:mm:ss', [System.Globalization.CultureInfo]::InvariantCulture)
                    if ($dtmLine -lt $Since) {
                        continue
                    }
                }
                $intLines++
                if ($strLine -match 'Cannot repair member file') {
                    $intCannot++
                } elseif ($strLine -match 'Repairing corrupted file|Repaired file') {
                    $intRepaired++
                }
            }
            $strState = 'Clean'
            if ($intLines -eq 0) {
                $strState = 'NoData'
            } elseif ($intCannot -gt 0) {
                $strState = 'NotRepaired'
            } elseif ($intRepaired -gt 0) {
                $strState = 'Repaired'
            }
            [pscustomobject]@{
                State = $strState
                RepairedCount = $intRepaired
                CannotRepairCount = $intCannot
                LineCount = $intLines
            }
        }

        function Read-SharedTextFile {
            param ([string]$Path)
            if (-not (Test-Path -LiteralPath $Path)) {
                return @()
            }
            $objStream = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
            try {
                $objReader = New-Object -TypeName 'System.IO.StreamReader' -ArgumentList $objStream
                return , ($objReader.ReadToEnd() -split "`r?`n")
            } finally {
                $objStream.Dispose()
            }
        }

        Write-RepairLog -Message ('Start: component store repair on {0}, source "{1}", limit access {2}, scan only {3}, WhatIf {4}.' -f $env:COMPUTERNAME, $Settings.Source, $Settings.LimitAccess, $Settings.ScanOnly, $Settings.WhatIf)
        $objResult = [pscustomobject][ordered]@{
            ComputerName = $env:COMPUTERNAME
            Status = ''
            ExitCode = 0
            Message = ''
            CheckHealth = ''
            DismExitCode = $null
            DismSource = ''
            SfcResult = ''
            RebootRequired = $false
            LogPath = $hashLog.Path
        }
        if (-not (Test-RepairAdmin)) {
            $objResult.Status = 'NotRun'
            $objResult.ExitCode = 3
            $objResult.Message = 'DISM and SFC need administrator rights.'
            Write-RepairLog -Level 'Error' -Message $objResult.Message
            return $objResult
        }

        $strDism = Join-Path -Path $env:windir -ChildPath 'System32\dism.exe'
        $objCheck = Invoke-RepairNative -FilePath $strDism -ArgumentList @('/Online', '/Cleanup-Image', '/CheckHealth', '/English')
        $strCheck = ($objCheck.Output | Where-Object -FilterScript { $_ -match 'component store' }) -join ' '
        $objResult.CheckHealth = $strCheck
        Write-RepairLog -Message ('CheckHealth exit code {0}: {1}' -f $objCheck.ExitCode, $strCheck)

        if ($Settings.WhatIf) {
            $objResult.Status = 'WhatIf'
            $objResult.ExitCode = 0
            if ($strCheck -notmatch 'No component store corruption detected') {
                $objResult.ExitCode = 1
            }
            if ($objResult.ExitCode -eq 0) {
                $objResult.Message = ('CheckHealth: {0}' -f $strCheck)
            } else {
                $objResult.Message = 'What if: run DISM /RestoreHealth'
                if (-not [string]::IsNullOrEmpty($Settings.Source)) {
                    $objResult.Message += (' with source {0}' -f $Settings.Source)
                }
                if (-not $Settings.SkipSfc) {
                    $objResult.Message += ', then sfc /scannow'
                }
                $objResult.Message += ('. CheckHealth: {0}' -f $strCheck)
            }
            Write-RepairLog -Message $objResult.Message
            return $objResult
        }

        if ($Settings.ScanOnly) {
            $objScan = Invoke-RepairNative -FilePath $strDism -ArgumentList @('/Online', '/Cleanup-Image', '/ScanHealth', '/English')
            $strScan = ($objScan.Output | Where-Object -FilterScript { $_ -match 'component store' }) -join ' '
            $objResult.DismExitCode = $objScan.ExitCode
            Write-RepairLog -Message ('ScanHealth exit code {0}: {1}' -f $objScan.ExitCode, $strScan)
            if ($objScan.ExitCode -ne 0) {
                $objResult.Status = 'Failed'
                $objResult.ExitCode = 2
                $objResult.Message = ('DISM /ScanHealth failed with code {0}: {1}' -f $objScan.ExitCode, (($objScan.Output | Select-Object -Last 3) -join ' '))
            } elseif ($strScan -match 'No component store corruption detected') {
                $objResult.Status = 'Healthy'
                $objResult.Message = $strScan
            } else {
                $objResult.Status = 'CorruptionFound'
                $objResult.ExitCode = 1
                $objResult.Message = $strScan
            }
            Write-RepairLog -Message $objResult.Message
            return $objResult
        }

        $strMountedIso = ''
        try {
            $listArg = New-Object -TypeName 'System.Collections.Generic.List[string]'
            $listArg.AddRange([string[]]@('/Online', '/Cleanup-Image', '/RestoreHealth', '/English'))
            if (-not [string]::IsNullOrEmpty($Settings.Source)) {
                $strSource = $Settings.Source
                if (-not (Test-Path -LiteralPath $strSource)) {
                    $objResult.Status = 'NotRun'
                    $objResult.ExitCode = 3
                    $objResult.Message = ('The source {0} was not found on {1}.' -f $strSource, $env:COMPUTERNAME)
                    Write-RepairLog -Level 'Error' -Message $objResult.Message
                    return $objResult
                }
                if ($strSource -match '\.iso$') {
                    $objDisk = Mount-DiskImage -ImagePath $strSource -PassThru -ErrorAction Stop
                    $strMountedIso = $strSource
                    $strLetter = ($objDisk | Get-Volume).DriveLetter
                    $strSource = ('{0}:\' -f $strLetter)
                    Write-RepairLog -Message ('Mounted {0} as {1}' -f $strMountedIso, $strSource)
                }
                if (Test-Path -LiteralPath $strSource -PathType Container) {
                    foreach ($strName in @('sources\install.wim', 'sources\install.esd')) {
                        $strCandidate = Join-Path -Path $strSource -ChildPath $strName
                        if (Test-Path -LiteralPath $strCandidate -PathType Leaf) {
                            $strSource = $strCandidate
                            break
                        }
                    }
                }
                if ($strSource -match '\.(wim|esd)$') {
                    $strKind = $Matches[1].ToUpperInvariant()
                    $intIndex = [int]$Settings.SourceIndex
                    $strEdition = (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -Name 'EditionID').EditionID
                    $intBuild = [Environment]::OSVersion.Version.Build
                    $arrImage = @(Get-WindowsImage -ImagePath $strSource -ErrorAction Stop)
                    if ($intIndex -eq 0) {
                        foreach ($objImage in $arrImage) {
                            $objDetail = Get-WindowsImage -ImagePath $strSource -Index $objImage.ImageIndex -ErrorAction Stop
                            if ($objDetail.EditionId -eq $strEdition) {
                                $intIndex = $objImage.ImageIndex
                                if ($objDetail.Version -notmatch ('^\d+\.\d+\.{0}\.' -f $intBuild)) {
                                    Write-RepairLog -Level 'Warning' -Message ('The image build {0} is not the build of this Windows ({1}). DISM can return 0x800f081f.' -f $objDetail.Version, $intBuild)
                                }
                                break
                            }
                        }
                    }
                    if ($intIndex -eq 0) {
                        $objResult.Status = 'NotRun'
                        $objResult.ExitCode = 3
                        $objResult.Message = ('No image in {0} has the edition {1}. Use -SourceIndex.' -f $strSource, $strEdition)
                        Write-RepairLog -Level 'Error' -Message $objResult.Message
                        return $objResult
                    }
                    $strSource = ('{0}:{1}:{2}' -f $strKind, $strSource, $intIndex)
                }
                $objResult.DismSource = $strSource
                $listArg.Add(('/Source:{0}' -f $strSource))
            }
            if ($Settings.LimitAccess) {
                $listArg.Add('/LimitAccess')
            }
            Write-RepairLog -Message ('Running dism.exe {0}' -f ($listArg -join ' '))
            $objDismRun = Invoke-RepairNative -FilePath $strDism -ArgumentList $listArg.ToArray()
        } finally {
            if (-not [string]::IsNullOrEmpty($strMountedIso)) {
                Dismount-DiskImage -ImagePath $strMountedIso -ErrorAction SilentlyContinue | Out-Null
                Write-RepairLog -Message ('Dismounted {0}' -f $strMountedIso)
            }
        }
        $objResult.DismExitCode = $objDismRun.ExitCode
        Write-RepairLog -Message ('RestoreHealth exit code {0}: {1}' -f $objDismRun.ExitCode, (($objDismRun.Output | Select-Object -Last 3) -join ' '))
        if ($objDismRun.ExitCode -eq 3010) {
            $objResult.RebootRequired = $true
        } elseif ($objDismRun.ExitCode -ne 0) {
            $objResult.Status = 'Failed'
            $objResult.ExitCode = 2
            $objResult.Message = ('DISM /RestoreHealth failed with code 0x{0:X8}.' -f $objDismRun.ExitCode)
            if ($objDismRun.ExitCode -eq -2146498283) {
                $objResult.Message += ' No repair source was found (0x800F0915), for example on a WSUS client. Use -Source with an image of the same build.'
            } elseif ($objDismRun.ExitCode -eq -2146498529) {
                $objResult.Message += ' The source files were not found (0x800F081F). Use -Source with an image of the same build.'
            }
            Write-RepairLog -Level 'Error' -Message $objResult.Message
            return $objResult
        }

        if (-not $Settings.SkipSfc) {
            $dtmSfc = (Get-Date).AddSeconds(-5)
            $objSfcRun = Invoke-RepairNative -FilePath (Join-Path -Path $env:windir -ChildPath 'System32\sfc.exe') -ArgumentList @('/scannow')
            $strSfcText = ($objSfcRun.Output | Where-Object -FilterScript { $_ -match 'Windows Resource Protection' }) -join ' '
            Write-RepairLog -Message ('sfc exit code {0}: {1}' -f $objSfcRun.ExitCode, $strSfcText)
            $objSfc = Get-SfcResultFromCbs -Line (Read-SharedTextFile -Path (Join-Path -Path $env:windir -ChildPath 'Logs\CBS\CBS.log')) -Since $dtmSfc
            $strState = $objSfc.State
            if ($strState -eq 'NoData') {
                if ($strSfcText -match 'did not find any integrity violations') {
                    $strState = 'Clean'
                } elseif ($strSfcText -match 'successfully repaired') {
                    $strState = 'Repaired'
                } elseif ($strSfcText -match 'unable to fix') {
                    $strState = 'NotRepaired'
                } else {
                    $strState = 'Unknown'
                }
            }
            $objResult.SfcResult = ('{0} (repaired {1}, cannot repair {2})' -f $strState, $objSfc.RepairedCount, $objSfc.CannotRepairCount)
            if (($strState -eq 'NotRepaired') -or ($strState -eq 'Unknown')) {
                $objResult.Status = 'SfcFailed'
                $objResult.ExitCode = 2
                $objResult.Message = ('DISM worked. SFC result: {0}. {1} See the [SR] lines in CBS.log.' -f $objResult.SfcResult, $strSfcText)
                Write-RepairLog -Level 'Error' -Message $objResult.Message
                return $objResult
            }
            if (($strState -eq 'Repaired') -or ($strSfcText -match 'restart')) {
                $objResult.RebootRequired = $true
            }
        }

        $objResult.Status = 'Healthy'
        $objResult.Message = ('DISM /RestoreHealth worked. SFC: {0}.' -f $objResult.SfcResult)
        if ($objResult.RebootRequired) {
            $objResult.Status = 'RepairedRebootRequired'
            $objResult.ExitCode = 3010
            $objResult.Message += ' Restart the computer to complete the repair.'
        }
        Write-RepairLog -Message $objResult.Message
        return $objResult
    }

    $hashSettings = @{
        Source = $Source
        SourceIndex = $SourceIndex
        LimitAccess = [bool]$LimitAccess
        ScanOnly = [bool]$ScanOnly
        SkipSfc = [bool]$SkipSfc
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
