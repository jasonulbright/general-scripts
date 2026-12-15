<#
.SYNOPSIS
    Finds .msi and .msp files in %windir%\Installer that no installed product or patch uses,
    and moves them out on request. It never deletes a file.

.DESCRIPTION
    Windows Installer keeps a copy of each installed package (.msi) and patch (.msp) in
    %windir%\Installer. Repair, patching and uninstall need these copies. Files that no
    product or patch uses only take disk space.

    The script makes the list of files in use from two sources and uses both:
        - The Windows Installer API (WindowsInstaller.Installer COM object): ProductsEx for
          all users and contexts, and PatchesEx for each product, with their LocalPackage
          property.
        - The registry: LocalPackage under
          HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Installer\UserData\*\Products and
          \Patches.
    A file in neither list is an orphan. The script reads only .msi and .msp files directly
    in %windir%\Installer, not the subfolders.

    The script also reports packages that are in use but missing. A missing package stops
    repair, patching and uninstall of that product. Use the MSI repair kit for those.

    Safety rules:
        - Report-only by default. -MoveTo moves the orphans to a folder that you give and
          writes a manifest (CSV) there. -RestoreFrom moves them back.
        - A move folder that the script creates is open only to Administrators and SYSTEM.
        - A restore moves only files from the folder of the manifest to .msi and .msp files
          directly in %windir%\Installer.
        - No move while an installation runs (the Global\_MSIExecute mutex, or the
          Installer\InProgress key).
        - No move when the API returns no products but the registry has some, or the API
          fails.
        - Files newer than -MinimumAgeDays are not orphans.

    With no -ComputerName, the script runs on this computer (ConfigMgr script, package or
    task sequence step under SYSTEM). With -ComputerName, it runs through PowerShell
    remoting (WinRM). -MoveTo and -RestoreFrom are paths on the target.

    Exit codes:
        0  No orphan and no missing package, or all orphans were moved (or restored).
        1  Orphans or missing packages were found and not changed.
        2  A move or restore failed, or an error stopped the script.
        3  Not run: no administrator rights, an installation is in progress, the in-use list
           is not reliable, or the restore manifest was not found.
        4  A remote computer did not answer (WinRM).

.PARAMETER ComputerName
    Computers to check: a short name, NetBIOS name, FQDN or IP address. Accepts pipeline
    input. With no value, the script runs on this computer.

.PARAMETER Credential
    Credential for the remote connection.

.PARAMETER ThrottleLimit
    Most remote computers at the same time. Default: 32.

.PARAMETER MinimumAgeDays
    Files changed in the last number of days are not orphans. Default: 7.

.PARAMETER MoveTo
    Folder on the target for the orphans, for example D:\InstallerOrphans. It must not be
    in %windir%\Installer.

.PARAMETER RestoreFrom
    A folder used with -MoveTo, or its manifest CSV. Moves the files back to
    %windir%\Installer.

.PARAMETER LogPath
    Log file on each target. Default: %windir%\CCM\Logs\FindOrphanedInstallerFiles.log when
    that folder exists, else %windir%\Logs\WindowsRepair\FindOrphanedInstallerFiles.log.

.EXAMPLE
    .\Find-OrphanedInstallerFiles.ps1 | Select-Object -ExpandProperty Orphans | Format-Table Name, SizeMB, Subject

    Lists the orphans on this computer.

.EXAMPLE
    .\Find-OrphanedInstallerFiles.ps1 -ComputerName TS01 -MoveTo 'D:\InstallerOrphans'

    Moves the orphans on TS01 to D:\InstallerOrphans.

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

    [ValidateRange(0, 3650)]
    [int]$MinimumAgeDays = 7,

    [string]$MoveTo,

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
            Component = 'FindOrphanedInstallerFiles'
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

        function Get-ComValue {
            param (
                $Object,
                [string]$Name,
                [object[]]$Argument = $null
            )
            return [System.__ComObject].InvokeMember($Name, [System.Reflection.BindingFlags]::GetProperty, $null, $Object, $Argument)
        }

        function Test-InstallInProgress {
            $objMutex = $null
            if ([System.Threading.Mutex]::TryOpenExisting('Global\_MSIExecute', [ref]$objMutex)) {
                $objMutex.Dispose()
                return $true
            }
            return (Test-Path -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Installer\InProgress')
        }

        $strInstaller = Join-Path -Path $env:windir -ChildPath 'Installer'
        $objResult = [pscustomobject][ordered]@{
            ComputerName = $env:COMPUTERNAME
            Status = 'Clean'
            ExitCode = 0
            Message = ''
            OrphanCount = 0
            OrphanSizeMB = 0
            Orphans = @()
            MissingPackages = @()
            MovedTo = ''
            LogPath = $hashLog.Path
        }
        if (-not (Test-RepairAdmin)) {
            $objResult.Status = 'NotRun'
            $objResult.ExitCode = 3
            $objResult.Message = 'The check needs administrator rights to read all products.'
            Write-RepairLog -Level 'Error' -Message $objResult.Message
            return $objResult
        }

        if (-not [string]::IsNullOrEmpty($Settings.RestoreFrom)) {
            $strManifest = $Settings.RestoreFrom
            if (Test-Path -LiteralPath $strManifest -PathType Container) {
                $strManifest = Join-Path -Path $strManifest -ChildPath 'InstallerOrphans.csv'
            }
            if (-not (Test-Path -LiteralPath $strManifest -PathType Leaf)) {
                $objResult.Status = 'NotRun'
                $objResult.ExitCode = 3
                $objResult.Message = ('The manifest {0} was not found.' -f $strManifest)
                Write-RepairLog -Level 'Error' -Message $objResult.Message
                return $objResult
            }
            $intBack = 0
            $intFail = 0
            # The manifest is input: a row can only move a file from the manifest folder to
            # an .msi or .msp file directly in %windir%\Installer.
            $strFrom = (Get-Item -LiteralPath $strManifest -Force).DirectoryName.TrimEnd('\') + '\'
            foreach ($objRow in @(Import-Csv -LiteralPath $strManifest)) {
                $strOriginal = ''
                $strMoved = ''
                try {
                    $strOriginal = [System.IO.Path]::GetFullPath([string]$objRow.OriginalPath)
                    $strMoved = [System.IO.Path]::GetFullPath([string]$objRow.MovedPath)
                    $boolAllowed = ([System.IO.Path]::GetDirectoryName($strOriginal) -eq $strInstaller) -and
                        (@('.msi', '.msp') -contains [System.IO.Path]::GetExtension($strOriginal)) -and
                        (-not [System.IO.Path]::GetFileName($strOriginal).Contains(':')) -and
                        $strMoved.StartsWith($strFrom, [System.StringComparison]::OrdinalIgnoreCase)
                } catch {
                    $boolAllowed = $false
                }
                if (-not $boolAllowed) {
                    $intFail++
                    Write-RepairLog -Level 'Error' -Message ('Not restored, the manifest row is not permitted: "{0}" to "{1}".' -f $objRow.MovedPath, $objRow.OriginalPath)
                    continue
                }
                if (-not (Test-Path -LiteralPath $strMoved -PathType Leaf)) {
                    continue
                }
                if (Test-Path -LiteralPath $strOriginal) {
                    Write-RepairLog -Level 'Warning' -Message ('Not restored, a file is already at {0}.' -f $strOriginal)
                    continue
                }
                if ($Settings.WhatIf) {
                    Write-RepairLog -Message ('What if: move {0} to {1}' -f $strMoved, $strOriginal)
                    $intBack++
                    continue
                }
                try {
                    Move-Item -LiteralPath $strMoved -Destination $strOriginal -ErrorAction Stop
                    $intBack++
                    Write-RepairLog -Message ('Restored {0}' -f $strOriginal)
                } catch {
                    $intFail++
                    Write-RepairLog -Level 'Error' -Message ('Restore failed for {0}: {1}' -f $strOriginal, $_.Exception.Message)
                }
            }
            $objResult.Status = 'Restored'
            if ($Settings.WhatIf) {
                $objResult.Status = 'WhatIf'
            }
            $objResult.Message = ('Restore: {0} file(s) moved back, {1} failed.' -f $intBack, $intFail)
            if ($intFail -gt 0) {
                $objResult.Status = 'RestoreFailed'
                $objResult.ExitCode = 2
            }
            Write-RepairLog -Message $objResult.Message
            return $objResult
        }

        Write-RepairLog -Message ('Start: installer cache check on {0}, minimum age {1} days, move to "{2}", WhatIf {3}.' -f $env:COMPUTERNAME, $Settings.MinimumAgeDays, $Settings.MoveTo, $Settings.WhatIf)
        $hashUsed = @{}
        $intComProduct = 0
        $intComPatch = 0
        $boolComFailed = $false
        $objMsi = $null
        try {
            $objMsi = New-Object -ComObject 'WindowsInstaller.Installer'
            try {
                $colProduct = $objMsi.ProductsEx('', 's-1-1-0', 7)
            } catch {
                $colProduct = $objMsi.ProductsEx('', '', 7)
            }
            foreach ($objProduct in $colProduct) {
                $intComProduct++
                $strCode = Get-ComValue -Object $objProduct -Name 'ProductCode'
                $strSid = Get-ComValue -Object $objProduct -Name 'UserSid'
                $intContext = Get-ComValue -Object $objProduct -Name 'Context'
                try {
                    $strPackage = Get-ComValue -Object $objProduct -Name 'InstallProperty' -Argument @('LocalPackage')
                    if (-not [string]::IsNullOrEmpty($strPackage)) {
                        $hashUsed[$strPackage.ToLowerInvariant()] = $strCode
                    }
                } catch {
                    Write-RepairLog -Level 'Warning' -Message ('No LocalPackage for product {0}.' -f $strCode)
                }
                try {
                    foreach ($objPatch in $objMsi.PatchesEx($strCode, $strSid, $intContext, 15)) {
                        $intComPatch++
                        try {
                            $strPatchPackage = Get-ComValue -Object $objPatch -Name 'PatchProperty' -Argument @('LocalPackage')
                            if (-not [string]::IsNullOrEmpty($strPatchPackage)) {
                                $hashUsed[$strPatchPackage.ToLowerInvariant()] = ('{0} patch {1}' -f $strCode, (Get-ComValue -Object $objPatch -Name 'PatchCode'))
                            }
                        } catch {
                            Write-RepairLog -Level 'Warning' -Message ('A patch of product {0} has no LocalPackage.' -f $strCode)
                        }
                    }
                } catch {
                    Write-RepairLog -Level 'Warning' -Message ('Patches of product {0} not read: {1}' -f $strCode, $_.Exception.Message)
                }
            }
        } catch {
            $boolComFailed = $true
            Write-RepairLog -Level 'Error' -Message ('The Windows Installer API failed: {0}' -f $_.Exception.Message)
        }

        $intRegProduct = 0
        $intRegPatch = 0
        $strUserData = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Installer\UserData'
        foreach ($objSid in @(Get-ChildItem -LiteralPath $strUserData -ErrorAction SilentlyContinue)) {
            foreach ($objProductKey in @(Get-ChildItem -LiteralPath (Join-Path -Path $objSid.PSPath -ChildPath 'Products') -ErrorAction SilentlyContinue)) {
                $objProps = Get-ItemProperty -LiteralPath (Join-Path -Path $objProductKey.PSPath -ChildPath 'InstallProperties') -Name 'LocalPackage' -ErrorAction SilentlyContinue
                if ($null -ne $objProps -and -not [string]::IsNullOrEmpty($objProps.LocalPackage)) {
                    $intRegProduct++
                    $strKey = $objProps.LocalPackage.ToLowerInvariant()
                    if (-not $hashUsed.ContainsKey($strKey)) {
                        $hashUsed[$strKey] = 'registry product ' + $objProductKey.PSChildName
                    }
                }
            }
            foreach ($objPatchKey in @(Get-ChildItem -LiteralPath (Join-Path -Path $objSid.PSPath -ChildPath 'Patches') -ErrorAction SilentlyContinue)) {
                $objProps = Get-ItemProperty -LiteralPath $objPatchKey.PSPath -Name 'LocalPackage' -ErrorAction SilentlyContinue
                if ($null -ne $objProps -and -not [string]::IsNullOrEmpty($objProps.LocalPackage)) {
                    $intRegPatch++
                    $strKey = $objProps.LocalPackage.ToLowerInvariant()
                    if (-not $hashUsed.ContainsKey($strKey)) {
                        $hashUsed[$strKey] = 'registry patch ' + $objPatchKey.PSChildName
                    }
                }
            }
        }
        Write-RepairLog -Message ('In use: API {0} products, {1} patches; registry {2} products, {3} patches; {4} files in the union.' -f $intComProduct, $intComPatch, $intRegProduct, $intRegPatch, $hashUsed.Count)
        $boolUnreliable = $boolComFailed -or (($intComProduct -eq 0) -and ($intRegProduct -gt 0))

        $listMissing = New-Object -TypeName 'System.Collections.Generic.List[object]'
        foreach ($strKey in $hashUsed.Keys) {
            if (-not (Test-Path -LiteralPath $strKey -PathType Leaf)) {
                $listMissing.Add([pscustomobject]@{
                    Path = $strKey
                    UsedBy = $hashUsed[$strKey]
                })
                Write-RepairLog -Level 'Warning' -Message ('Missing package {0}, used by {1}' -f $strKey, $hashUsed[$strKey])
            }
        }

        $dtmLimit = (Get-Date).AddDays(-1 * $Settings.MinimumAgeDays)
        $listOrphan = New-Object -TypeName 'System.Collections.Generic.List[object]'
        foreach ($objFile in @(Get-ChildItem -LiteralPath $strInstaller -File -Force -ErrorAction Stop | Where-Object -FilterScript { ($_.Extension -eq '.msi') -or ($_.Extension -eq '.msp') })) {
            if ($hashUsed.ContainsKey($objFile.FullName.ToLowerInvariant())) {
                continue
            }
            if ($objFile.LastWriteTime -gt $dtmLimit) {
                continue
            }
            $strTitle = ''
            $strSubject = ''
            $strAuthor = ''
            if ($null -ne $objMsi) {
                try {
                    $objSummary = Get-ComValue -Object $objMsi -Name 'SummaryInformation' -Argument @($objFile.FullName, 0)
                    $strTitle = [string](Get-ComValue -Object $objSummary -Name 'Property' -Argument @(2))
                    $strSubject = [string](Get-ComValue -Object $objSummary -Name 'Property' -Argument @(3))
                    $strAuthor = [string](Get-ComValue -Object $objSummary -Name 'Property' -Argument @(4))
                } catch {
                    $strTitle = '(summary not readable)'
                }
            }
            $listOrphan.Add([pscustomobject][ordered]@{
                Name = $objFile.Name
                Path = $objFile.FullName
                SizeMB = [math]::Round($objFile.Length / 1MB, 2)
                LastWriteTime = $objFile.LastWriteTime
                Title = $strTitle
                Subject = $strSubject
                Author = $strAuthor
            })
        }
        $dblTotal = 0
        foreach ($objOrphan in $listOrphan) {
            $dblTotal += $objOrphan.SizeMB
        }
        $objResult.Orphans = $listOrphan.ToArray()
        $objResult.OrphanCount = $listOrphan.Count
        $objResult.OrphanSizeMB = [math]::Round($dblTotal, 2)
        $objResult.MissingPackages = $listMissing.ToArray()
        foreach ($objOrphan in $listOrphan) {
            Write-RepairLog -Message ('Orphan: {0} ({1} MB) {2} | {3}' -f $objOrphan.Path, $objOrphan.SizeMB, $objOrphan.Subject, $objOrphan.Author)
        }
        $strSummary = ('{0} orphan(s), {1} MB. {2} missing package(s).' -f $listOrphan.Count, $objResult.OrphanSizeMB, $listMissing.Count)

        if ([string]::IsNullOrEmpty($Settings.MoveTo) -or ($listOrphan.Count -eq 0)) {
            if (($listOrphan.Count -gt 0) -or ($listMissing.Count -gt 0)) {
                $objResult.Status = 'Found'
                $objResult.ExitCode = 1
            }
            $objResult.Message = $strSummary
            if ($boolUnreliable) {
                $objResult.Message += ' The in-use list is not reliable (the API failed or returned no products). Do not act on the orphan list.'
            }
            Write-RepairLog -Message $objResult.Message
            return $objResult
        }

        $strMoveTo = [System.IO.Path]::GetFullPath($Settings.MoveTo)
        if ($strMoveTo.TrimEnd('\').StartsWith($strInstaller, [System.StringComparison]::OrdinalIgnoreCase)) {
            $objResult.Status = 'NotRun'
            $objResult.ExitCode = 3
            $objResult.Message = '-MoveTo must not be in %windir%\Installer. ' + $strSummary
            Write-RepairLog -Level 'Error' -Message $objResult.Message
            return $objResult
        }
        if ($boolUnreliable) {
            $objResult.Status = 'NotRun'
            $objResult.ExitCode = 3
            $objResult.Message = 'No move: the in-use list is not reliable (the API failed or returned no products). ' + $strSummary
            Write-RepairLog -Level 'Error' -Message $objResult.Message
            return $objResult
        }
        if (Test-InstallInProgress) {
            $objResult.Status = 'NotRun'
            $objResult.ExitCode = 3
            $objResult.Message = 'No move: a Windows Installer installation is in progress. ' + $strSummary
            Write-RepairLog -Level 'Warning' -Message $objResult.Message
            return $objResult
        }
        if ($Settings.WhatIf) {
            $objResult.Status = 'WhatIf'
            $objResult.ExitCode = 1
            $objResult.Message = ('What if: move {0} orphan(s) ({1} MB) to {2}.' -f $listOrphan.Count, $objResult.OrphanSizeMB, $strMoveTo)
            Write-RepairLog -Message $objResult.Message
            return $objResult
        }

        if (-not (Test-Path -LiteralPath $strMoveTo)) {
            [void](New-Item -Path $strMoveTo -ItemType Directory -Force)
            # A restore puts these files into %windir%\Installer: only Administrators and SYSTEM
            # can write here.
            try {
                $objAcl = New-Object -TypeName 'System.Security.AccessControl.DirectorySecurity'
                $objAcl.SetAccessRuleProtection($true, $false)
                foreach ($strSid in @('S-1-5-32-544', 'S-1-5-18')) {
                    $objSid = New-Object -TypeName 'System.Security.Principal.SecurityIdentifier' -ArgumentList $strSid
                    $objRule = New-Object -TypeName 'System.Security.AccessControl.FileSystemAccessRule' -ArgumentList $objSid, 'FullControl', 'ContainerInherit, ObjectInherit', 'None', 'Allow'
                    $objAcl.AddAccessRule($objRule)
                }
                Set-Acl -LiteralPath $strMoveTo -AclObject $objAcl -ErrorAction Stop
            } catch {
                Remove-Item -LiteralPath $strMoveTo -Force -ErrorAction SilentlyContinue
                $objResult.Status = 'NotRun'
                $objResult.ExitCode = 3
                $objResult.Message = ('No move: the permissions of {0} could not be set: {1} {2}' -f $strMoveTo, $_.Exception.Message, $strSummary)
                Write-RepairLog -Level 'Error' -Message $objResult.Message
                return $objResult
            }
        }
        $strManifest = Join-Path -Path $strMoveTo -ChildPath 'InstallerOrphans.csv'
        $intMoved = 0
        $intFailed = 0
        foreach ($objOrphan in $listOrphan) {
            $strTarget = Join-Path -Path $strMoveTo -ChildPath $objOrphan.Name
            try {
                if (Test-Path -LiteralPath $strTarget) {
                    throw ('A file is already at {0}.' -f $strTarget)
                }
                Move-Item -LiteralPath $objOrphan.Path -Destination $strTarget -ErrorAction Stop
                $intMoved++
                [pscustomobject][ordered]@{
                    OriginalPath = $objOrphan.Path
                    MovedPath = $strTarget
                    SizeMB = $objOrphan.SizeMB
                    Title = $objOrphan.Title
                    Subject = $objOrphan.Subject
                    Author = $objOrphan.Author
                    MovedAt = (Get-Date).ToString('s')
                } | Export-Csv -LiteralPath $strManifest -Append -NoTypeInformation -Encoding UTF8
                Write-RepairLog -Message ('Moved {0} to {1}' -f $objOrphan.Path, $strTarget)
            } catch {
                $intFailed++
                Write-RepairLog -Level 'Error' -Message ('Move failed for {0}: {1}' -f $objOrphan.Path, $_.Exception.Message)
            }
        }
        $objResult.MovedTo = $strMoveTo
        $objResult.Message = ('Moved {0} of {1} orphan(s) to {2}; {3} failed. Manifest: {4}. {5} missing package(s).' -f $intMoved, $listOrphan.Count, $strMoveTo, $intFailed, $strManifest, $listMissing.Count)
        if ($intFailed -gt 0) {
            $objResult.Status = 'MoveFailed'
            $objResult.ExitCode = 2
        } elseif ($listMissing.Count -gt 0) {
            $objResult.Status = 'MovedMissingFound'
            $objResult.ExitCode = 1
        } else {
            $objResult.Status = 'Moved'
        }
        Write-RepairLog -Message $objResult.Message
        return $objResult
    }

    $hashSettings = @{
        MinimumAgeDays = $MinimumAgeDays
        MoveTo = $MoveTo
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
