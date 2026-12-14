<#
.SYNOPSIS
    Silently updates the Adobe Creative Cloud desktop app when the installer is newer than
    the installed copy.

.DESCRIPTION
    Reads the installed version of the Creative Cloud desktop app and the version of the
    installer. When the installer is newer, the script prepares the computer and runs the
    installer silently. When the installed copy is the same version or newer, it changes
    nothing and returns 0.

    Installed version: the DisplayVersion of the Add or Remove Programs entry named
    "Adobe Creative Cloud" (64-bit and 32-bit registry views). When no entry has a version,
    the file version of "Creative Cloud.exe" in the ACC folder is used.

    Installer version: -TargetVersion when given. Otherwise the ProductVersion of the
    installer file (.exe), or the ProductVersion property of the package (.msi). The
    bootstrapper of an Admin Console package can carry a version that is not the desktop
    app version. Give -TargetVersion for such a package.

    Prepare steps, in this order:
        1. Wait until no other Adobe or Windows Installer installation runs
           (processes Set-up and PDApp, and the Windows Installer execution mutex).
        2. Write the AppsPanel setting of ServiceConfig.xml to the log (read only).
        3. Stop the Creative Cloud desktop app processes (unless -LeaveProcessesRunning).
           Creative Cloud applications such as Photoshop are not stopped.

    Adobe documents no machine registry value or file that turns on app auto-update or
    "Remove older versions". Those are Admin Console self-service policies and package
    options, and a per-user choice in the desktop app. This script sets none of them.

    Install commands:
        .exe   <installer> --silent [--INSTALLLANGUAGE=<language>]
        .msi   msiexec.exe /i <package> /qn /norestart /l*v <log>

    After the installer ends, the script waits for the Set-up and PDApp processes to end,
    then reads the installed version again.

    Exit codes:
        0     Updated, or the installed copy is already current (also -WhatIf).
        3010  Updated. A restart is required.
        1     The installer returned an error code. The log has the code.
        2     Bad input: the installer is missing or of an unknown type, or no installer
              version could be read.
        3     The desktop app is not installed, and -InstallIfMissing is not set. Nothing
              changed.
        4     Another installation still ran at the end of the wait. Nothing changed.
        5     The installer did not end within -TimeoutMinutes.
        6     The installer reported success, but the installed version is still lower
              than the installer version.

.PARAMETER InstallerPath
    Full path of the installer: the standalone Creative Cloud desktop app installer
    (Set-up.exe), the setup.exe in the Build folder of an Admin Console package, or the
    .msi of the package. A package setup.exe must stay in its Build folder.

.PARAMETER TargetVersion
    The desktop app version that the installer installs, for example 6.7.0.278. Overrides
    the version read from the installer file.

.PARAMETER InstallLanguage
    Language code for --INSTALLLANGUAGE, for example en_US. Used with an .exe installer
    only. Default: not passed.

.PARAMETER InstallIfMissing
    Install the desktop app when it is not installed. Default: exit 3 and change nothing.

.PARAMETER LeaveProcessesRunning
    Do not stop the desktop app processes before the update.

.PARAMETER WaitMinutes
    Minutes to wait for another installation to end, before and after the update.
    Default: 15.

.PARAMETER TimeoutMinutes
    Minutes to wait for the installer process. Default: 60.

.PARAMETER LogPath
    Log file. Default: %windir%\CCM\Logs\Update-AdobeCreativeCloud.log when the CCM\Logs
    folder exists, otherwise %windir%\Temp\Update-AdobeCreativeCloud.log.

.EXAMPLE
    .\Update-AdobeCreativeCloud.ps1 -InstallerPath 'D:\Source\ACC\Set-up.exe'

    Updates the desktop app when Set-up.exe is newer than the installed copy.

.EXAMPLE
    .\Update-AdobeCreativeCloud.ps1 -InstallerPath '.\Build\setup.exe' -TargetVersion 6.7.0.278 -InstallLanguage en_US

    Updates from an Admin Console package. The package bootstrapper version is not the
    desktop app version, so the target version is given.

.EXAMPLE
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Update-AdobeCreativeCloud.ps1 -InstallerPath "%~dp0Set-up.exe"

    The form for a ConfigMgr program or a task sequence Run Command Line step.

.NOTES
    Version: 1.0.20261213.0
    Runs in Windows PowerShell 5.1 and PowerShell 7. Needs administrative rights.
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param (
    [Parameter(Mandatory = $true)]
    [string]$InstallerPath,

    [version]$TargetVersion,

    [ValidatePattern('^[a-z]{2}_[A-Z]{2}$')]
    [string]$InstallLanguage,

    [switch]$InstallIfMissing,

    [switch]$LeaveProcessesRunning,

    [ValidateRange(0, 240)]
    [int]$WaitMinutes = 15,

    [ValidateRange(1, 600)]
    [int]$TimeoutMinutes = 60,

    [string]$LogPath
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

if ([string]::IsNullOrEmpty($LogPath)) {
    $strCcmLogs = Join-Path -Path $env:windir -ChildPath 'CCM\Logs'
    if (Test-Path -LiteralPath $strCcmLogs -PathType Container) {
        $LogPath = Join-Path -Path $strCcmLogs -ChildPath 'Update-AdobeCreativeCloud.log'
    } else {
        $LogPath = Join-Path -Path $env:windir -ChildPath 'Temp\Update-AdobeCreativeCloud.log'
    }
}

function Write-AccLog {
    # .SYNOPSIS
    # Appends one line to the log file and writes it to the information stream.
    #
    # .DESCRIPTION
    # Creates the folder when it is missing. A file larger than 1 MB is renamed to the same
    # name with a .lo_ extension, as the ConfigMgr client does. A log failure never stops
    # the update.
    #
    # .PARAMETER Level
    # INFO, WARN or ERROR.
    #
    # .PARAMETER Message
    # The text of the line.
    #
    # .EXAMPLE
    # Write-AccLog -Level INFO -Message 'Start'
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # None.
    param (
        [ValidateSet('INFO', 'WARN', 'ERROR')]
        [string]$Level = 'INFO',

        [Parameter(Mandatory = $true)]
        [string]$Message
    )

    $strLine = '{0}  {1,-5}  {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss.fff'), $Level, $Message
    Write-Information -MessageData $strLine -InformationAction Continue
    try {
        $strFolder = Split-Path -Path $LogPath -Parent
        if (-not (Test-Path -LiteralPath $strFolder -PathType Container)) {
            [void](New-Item -Path $strFolder -ItemType Directory -Force -WhatIf:$false)
        }
        if (Test-Path -LiteralPath $LogPath -PathType Leaf) {
            if ((Get-Item -LiteralPath $LogPath).Length -gt 1MB) {
                $strOld = [System.IO.Path]::ChangeExtension($LogPath, '.lo_')
                Move-Item -LiteralPath $LogPath -Destination $strOld -Force -WhatIf:$false
            }
        }
        Add-Content -LiteralPath $LogPath -Value $strLine -Encoding UTF8 -WhatIf:$false
    } catch {
        Write-Debug -Message ('Log write failed: {0}' -f $_.Exception.Message)
    }
}

function ConvertTo-AccVersion {
    # .SYNOPSIS
    # Converts a version text such as "6.7.0.278" or "6, 7, 0, 278" to a [version].
    #
    # .DESCRIPTION
    # Takes the first run of two to four dot-separated numbers. Returns $null when the text
    # holds no version.
    #
    # .PARAMETER Text
    # The version text.
    #
    # .EXAMPLE
    # ConvertTo-AccVersion -Text '6, 7, 0, 278'
    #
    # # Returns 6.7.0.278.
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [version] or $null.
    param (
        [AllowNull()]
        [AllowEmptyString()]
        [string]$Text
    )

    if ([string]::IsNullOrWhiteSpace($Text)) {
        return $null
    }
    $strNormal = $Text -replace '\s*,\s*', '.'
    $objMatch = [regex]::Match($strNormal, '\d+(\.\d+){1,3}')
    if (-not $objMatch.Success) {
        return $null
    }
    $objVersion = $null
    if ([version]::TryParse($objMatch.Value, [ref]$objVersion)) {
        return $objVersion
    }
    return $null
}

function Get-AccInstalledVersion {
    # .SYNOPSIS
    # Returns the installed Creative Cloud desktop app version, or $null.
    #
    # .DESCRIPTION
    # Reads the Add or Remove Programs entries with the display name "Adobe Creative Cloud"
    # in the 64-bit and 32-bit registry views. The registry views are opened directly, so a
    # 32-bit PowerShell reads both. When no entry has a version, the file version of
    # Creative Cloud.exe in the ACC folder under Program Files or Program Files (x86) is
    # used. The highest version found is returned.
    #
    # .EXAMPLE
    # Get-AccInstalledVersion
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [pscustomobject] with Version and Source, or $null.
    $listFound = New-Object -TypeName 'System.Collections.Generic.List[object]'
    $strUninstall = 'SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'
    foreach ($enumView in @([Microsoft.Win32.RegistryView]::Registry64, [Microsoft.Win32.RegistryView]::Registry32)) {
        $objBase = $null
        try {
            $objBase = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, $enumView)
            $objUninstall = $objBase.OpenSubKey($strUninstall)
            if ($null -eq $objUninstall) {
                continue
            }
            try {
                foreach ($strName in $objUninstall.GetSubKeyNames()) {
                    $objKey = $objUninstall.OpenSubKey($strName)
                    if ($null -eq $objKey) {
                        continue
                    }
                    try {
                        if ([string]$objKey.GetValue('DisplayName') -eq 'Adobe Creative Cloud') {
                            $objVersion = ConvertTo-AccVersion -Text ([string]$objKey.GetValue('DisplayVersion'))
                            if ($null -ne $objVersion) {
                                $listFound.Add([pscustomobject]@{
                                        Version = $objVersion
                                        Source = ('HKLM\{0}\{1} ({2})' -f $strUninstall, $strName, $enumView)
                                    })
                            }
                        }
                    } finally {
                        $objKey.Close()
                    }
                }
            } finally {
                $objUninstall.Close()
            }
        } finally {
            if ($null -ne $objBase) {
                $objBase.Close()
            }
        }
    }

    if ($listFound.Count -eq 0) {
        $arrRoot = @(${env:ProgramFiles(x86)}, $env:ProgramFiles) | Where-Object { -not [string]::IsNullOrEmpty($_) } | Select-Object -Unique
        foreach ($strRoot in $arrRoot) {
            $strExe = Join-Path -Path $strRoot -ChildPath 'Adobe\Adobe Creative Cloud\ACC\Creative Cloud.exe'
            if (Test-Path -LiteralPath $strExe -PathType Leaf) {
                $objInfo = (Get-Item -LiteralPath $strExe).VersionInfo
                $objVersion = ConvertTo-AccVersion -Text $objInfo.ProductVersion
                if ($null -eq $objVersion) {
                    $objVersion = ConvertTo-AccVersion -Text $objInfo.FileVersion
                }
                if ($null -ne $objVersion) {
                    $listFound.Add([pscustomobject]@{
                            Version = $objVersion
                            Source = $strExe
                        })
                }
            }
        }
    }

    if ($listFound.Count -eq 0) {
        return $null
    }
    return ($listFound | Sort-Object -Property 'Version' -Descending | Select-Object -First 1)
}

function Get-AccMsiProductVersion {
    # .SYNOPSIS
    # Returns the ProductVersion property of an .msi file, or $null.
    #
    # .PARAMETER Path
    # Full path of the .msi file.
    #
    # .EXAMPLE
    # Get-AccMsiProductVersion -Path 'D:\Build\ACC.msi'
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [string] or $null.
    param (
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    $objInstaller = $null
    $objDatabase = $null
    $objView = $null
    $objRecord = $null
    try {
        $objInstaller = New-Object -ComObject 'WindowsInstaller.Installer'
        $objDatabase = $objInstaller.GetType().InvokeMember('OpenDatabase', 'InvokeMethod', $null, $objInstaller, @($Path, 0))
        $objView = $objDatabase.GetType().InvokeMember('OpenView', 'InvokeMethod', $null, $objDatabase, @('SELECT `Value` FROM `Property` WHERE `Property` = ''ProductVersion'''))
        [void]$objView.GetType().InvokeMember('Execute', 'InvokeMethod', $null, $objView, $null)
        $objRecord = $objView.GetType().InvokeMember('Fetch', 'InvokeMethod', $null, $objView, $null)
        if ($null -eq $objRecord) {
            return $null
        }
        return [string]$objRecord.GetType().InvokeMember('StringData', 'GetProperty', $null, $objRecord, @(1))
    } catch {
        Write-AccLog -Level WARN -Message ('The MSI ProductVersion was not read: {0}' -f $_.Exception.Message)
        return $null
    } finally {
        if ($null -ne $objView) {
            try {
                [void]$objView.GetType().InvokeMember('Close', 'InvokeMethod', $null, $objView, $null)
            } catch {
                Write-Debug -Message ('MSI view close failed: {0}' -f $_.Exception.Message)
            }
        }
        foreach ($objCom in @($objRecord, $objView, $objDatabase, $objInstaller)) {
            if ($null -ne $objCom) {
                [void][System.Runtime.InteropServices.Marshal]::ReleaseComObject($objCom)
            }
        }
    }
}

function Test-AccInstallRunning {
    # .SYNOPSIS
    # Returns the names of the installations that run now. An empty array means none.
    #
    # .DESCRIPTION
    # Looks for the Adobe installer processes Set-up and PDApp, and for the Windows
    # Installer execution mutex (Global\_MSIExecute), which exists while an MSI
    # installation runs.
    #
    # .EXAMPLE
    # Test-AccInstallRunning
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [string[]]
    $listRunning = New-Object -TypeName 'System.Collections.Generic.List[string]'
    foreach ($strName in @('Set-up', 'PDApp')) {
        $arrProcess = @(Get-Process -Name $strName -ErrorAction SilentlyContinue)
        if ($arrProcess.Count -gt 0) {
            $listRunning.Add(('{0} (process id {1})' -f $strName, (($arrProcess | ForEach-Object { $_.Id }) -join ',')))
        }
    }
    $objMutex = $null
    try {
        if ([System.Threading.Mutex]::TryOpenExisting('Global\_MSIExecute', [ref]$objMutex)) {
            $listRunning.Add('Windows Installer (Global\_MSIExecute)')
        }
    } catch [System.UnauthorizedAccessException] {
        $listRunning.Add('Windows Installer (Global\_MSIExecute)')
    } finally {
        if ($null -ne $objMutex) {
            $objMutex.Dispose()
        }
    }
    return , $listRunning.ToArray()
}

function Wait-AccInstallIdle {
    # .SYNOPSIS
    # Waits until no installation runs. Returns $true when idle, $false at the time limit.
    #
    # .PARAMETER Minutes
    # The time limit in minutes.
    #
    # .PARAMETER Reason
    # Text for the log line, for example "before the update".
    #
    # .EXAMPLE
    # Wait-AccInstallIdle -Minutes 15 -Reason 'before the update'
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [bool]
    param (
        [Parameter(Mandatory = $true)]
        [int]$Minutes,

        [Parameter(Mandatory = $true)]
        [string]$Reason
    )

    $dtEnd = (Get-Date).AddMinutes($Minutes)
    $boolLogged = $false
    while ($true) {
        $arrRunning = Test-AccInstallRunning
        if ($arrRunning.Count -eq 0) {
            return $true
        }
        if (-not $boolLogged) {
            Write-AccLog -Level INFO -Message ('Waiting {0}, up to {1} minutes, for: {2}' -f $Reason, $Minutes, ($arrRunning -join '; '))
            $boolLogged = $true
        }
        if ((Get-Date) -ge $dtEnd) {
            Write-AccLog -Level ERROR -Message ('Still running {0}: {1}' -f $Reason, ($arrRunning -join '; '))
            return $false
        }
        Start-Sleep -Seconds 10
    }
}

function Write-AccServiceConfig {
    # .SYNOPSIS
    # Writes the AppsPanel setting of ServiceConfig.xml to the log. Changes nothing.
    #
    # .DESCRIPTION
    # The file is C:\Program Files (x86)\Common Files\Adobe\OOBE\Configs\ServiceConfig.xml.
    # AppsPanel visible = false hides the Apps panel, so users cannot install or update
    # Creative Cloud applications from the desktop app.
    #
    # .EXAMPLE
    # Write-AccServiceConfig
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # None.
    $strRoot = ${env:ProgramFiles(x86)}
    if ([string]::IsNullOrEmpty($strRoot)) {
        $strRoot = $env:ProgramFiles
    }
    $strPath = Join-Path -Path $strRoot -ChildPath 'Common Files\Adobe\OOBE\Configs\ServiceConfig.xml'
    if (-not (Test-Path -LiteralPath $strPath -PathType Leaf)) {
        Write-AccLog -Level INFO -Message ('ServiceConfig.xml: not present ({0})' -f $strPath)
        return
    }
    try {
        [xml]$xmlConfig = Get-Content -LiteralPath $strPath -Raw
        $objPanel = $xmlConfig.SelectSingleNode("//panel[name='AppsPanel']/visible")
        if ($null -eq $objPanel) {
            Write-AccLog -Level INFO -Message ('ServiceConfig.xml: no AppsPanel setting ({0})' -f $strPath)
        } else {
            Write-AccLog -Level INFO -Message ('ServiceConfig.xml: AppsPanel visible = {0} ({1})' -f $objPanel.InnerText.Trim(), $strPath)
        }
    } catch {
        Write-AccLog -Level WARN -Message ('ServiceConfig.xml was not read: {0}' -f $_.Exception.Message)
    }
}

function Stop-AccProcess {
    # .SYNOPSIS
    # Stops the Creative Cloud desktop app processes. Returns the count stopped.
    #
    # .DESCRIPTION
    # A process is stopped when its executable is under one of the desktop app folders
    # (Adobe Creative Cloud, Adobe Creative Cloud Experience, Common Files\Adobe\Adobe
    # Desktop Common, Common Files\Adobe\Creative Cloud Libraries), or when its name is one
    # of the desktop app process names. Application processes such as Photoshop are under
    # other folders and are not stopped. Services are not stopped.
    #
    # .EXAMPLE
    # Stop-AccProcess
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [int]
    $arrName = @(
        'Creative Cloud',
        'Creative Cloud Helper',
        'Creative Cloud UI Helper',
        'Adobe Desktop Service',
        'AdobeIPCBroker',
        'CCXProcess',
        'CCLibrary',
        'CoreSync',
        'Adobe CEF Helper',
        'AdobeNotificationClient'
    )
    $listRoot = New-Object -TypeName 'System.Collections.Generic.List[string]'
    foreach ($strProgramFiles in (@(${env:ProgramFiles(x86)}, $env:ProgramFiles) | Where-Object { -not [string]::IsNullOrEmpty($_) } | Select-Object -Unique)) {
        foreach ($strChild in @('Adobe\Adobe Creative Cloud\', 'Adobe\Adobe Creative Cloud Experience\', 'Common Files\Adobe\Adobe Desktop Common\', 'Common Files\Adobe\Creative Cloud Libraries\')) {
            $listRoot.Add((Join-Path -Path $strProgramFiles -ChildPath $strChild))
        }
    }

    $intStopped = 0
    foreach ($objProcess in @(Get-Process -ErrorAction SilentlyContinue)) {
        $strPath = $null
        try {
            $strPath = $objProcess.Path
        } catch {
            $strPath = $null
        }
        $boolMatch = $arrName -contains $objProcess.ProcessName
        if ((-not $boolMatch) -and (-not [string]::IsNullOrEmpty($strPath))) {
            foreach ($strRoot in $listRoot) {
                if ($strPath.StartsWith($strRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
                    $boolMatch = $true
                    break
                }
            }
        }
        if (-not $boolMatch) {
            continue
        }
        try {
            Stop-Process -Id $objProcess.Id -Force -ErrorAction Stop
            Write-AccLog -Level INFO -Message ('Stopped {0} (process id {1}, {2})' -f $objProcess.ProcessName, $objProcess.Id, $strPath)
            $intStopped++
        } catch {
            $strError = $_.Exception.Message
            $boolGone = $false
            try {
                $boolGone = $objProcess.HasExited
            } catch {
                $boolGone = $false
            }
            if (-not $boolGone) {
                Write-AccLog -Level WARN -Message ('Not stopped: {0} (process id {1}): {2}' -f $objProcess.ProcessName, $objProcess.Id, $strError)
            }
        }
    }
    return $intStopped
}

# Main

if (-not (Test-Path -LiteralPath $InstallerPath -PathType Leaf)) {
    Write-AccLog -Level ERROR -Message ('Installer not found: {0}' -f $InstallerPath)
    exit 2
}
$strInstaller = (Resolve-Path -LiteralPath $InstallerPath).ProviderPath
$strExtension = [System.IO.Path]::GetExtension($strInstaller).ToLowerInvariant()
if (@('.exe', '.msi') -notcontains $strExtension) {
    Write-AccLog -Level ERROR -Message ('The installer is not an .exe or .msi file: {0}' -f $strInstaller)
    exit 2
}

Write-AccLog -Level INFO -Message ('Start: installer {0}, PowerShell {1}, 64-bit process {2}, user {3}' -f $strInstaller, $PSVersionTable.PSVersion, [Environment]::Is64BitProcess, [Security.Principal.WindowsIdentity]::GetCurrent().Name)

$objTarget = $TargetVersion
$strTargetSource = '-TargetVersion'
if ($null -eq $objTarget) {
    if ($strExtension -eq '.msi') {
        $objTarget = ConvertTo-AccVersion -Text (Get-AccMsiProductVersion -Path $strInstaller)
        $strTargetSource = 'MSI ProductVersion'
    } else {
        $objInfo = (Get-Item -LiteralPath $strInstaller).VersionInfo
        $objTarget = ConvertTo-AccVersion -Text $objInfo.ProductVersion
        $strTargetSource = 'file ProductVersion'
        if ($null -eq $objTarget) {
            $objTarget = ConvertTo-AccVersion -Text $objInfo.FileVersion
            $strTargetSource = 'file FileVersion'
        }
    }
}
if ($null -eq $objTarget) {
    Write-AccLog -Level ERROR -Message 'No installer version was read. Give -TargetVersion.'
    exit 2
}
Write-AccLog -Level INFO -Message ('Installer version: {0} ({1})' -f $objTarget, $strTargetSource)

$objInstalled = Get-AccInstalledVersion
if ($null -eq $objInstalled) {
    if (-not $InstallIfMissing) {
        Write-AccLog -Level INFO -Message 'The Creative Cloud desktop app is not installed. Nothing changed (use -InstallIfMissing to install it).'
        exit 3
    }
    Write-AccLog -Level INFO -Message 'The Creative Cloud desktop app is not installed. -InstallIfMissing is set.'
} else {
    Write-AccLog -Level INFO -Message ('Installed version: {0} ({1})' -f $objInstalled.Version, $objInstalled.Source)
    if ($objInstalled.Version -ge $objTarget) {
        Write-AccLog -Level INFO -Message 'The installed copy is current. Nothing changed.'
        exit 0
    }
}

if (-not $PSCmdlet.ShouldProcess(('Creative Cloud desktop app on {0}' -f $env:COMPUTERNAME), ('Update to {0} with {1}' -f $objTarget, $strInstaller))) {
    Write-AccLog -Level INFO -Message 'WhatIf: no change.'
    exit 0
}

# Prepare
if (-not (Wait-AccInstallIdle -Minutes $WaitMinutes -Reason 'before the update')) {
    exit 4
}
Write-AccServiceConfig
if ($LeaveProcessesRunning) {
    Write-AccLog -Level INFO -Message 'The desktop app processes are left running (-LeaveProcessesRunning).'
} else {
    $intStopped = Stop-AccProcess
    Write-AccLog -Level INFO -Message ('Desktop app processes stopped: {0}' -f $intStopped)
}

# Install
$strFolder = Split-Path -Path $strInstaller -Parent
if ($strExtension -eq '.msi') {
    $strMsiLog = [System.IO.Path]::ChangeExtension($LogPath, '.msi.log')
    $strFile = Join-Path -Path $env:windir -ChildPath 'System32\msiexec.exe'
    $strArguments = '/i "{0}" /qn /norestart /l*v "{1}"' -f $strInstaller, $strMsiLog
} else {
    $strFile = $strInstaller
    $strArguments = '--silent'
    if (-not [string]::IsNullOrEmpty($InstallLanguage)) {
        $strArguments += (' --INSTALLLANGUAGE={0}' -f $InstallLanguage)
    }
}
Write-AccLog -Level INFO -Message ('Run: "{0}" {1}' -f $strFile, $strArguments)

$objProcess = $null
try {
    $objProcess = Start-Process -FilePath $strFile -ArgumentList $strArguments -WorkingDirectory $strFolder -WindowStyle Hidden -PassThru
} catch {
    Write-AccLog -Level ERROR -Message ('The installer did not start: {0}' -f $_.Exception.Message)
    exit 1
}
if (-not $objProcess.WaitForExit($TimeoutMinutes * 60 * 1000)) {
    Write-AccLog -Level ERROR -Message ('The installer (process id {0}) did not end within {1} minutes. It was left running.' -f $objProcess.Id, $TimeoutMinutes)
    exit 5
}
$objProcess.WaitForExit()
$intCode = $objProcess.ExitCode
Write-AccLog -Level INFO -Message ('Installer exit code: {0}' -f $intCode)

if (@(0, 1641, 3010) -notcontains $intCode) {
    Write-AccLog -Level ERROR -Message ('The installer failed with exit code {0}.' -f $intCode)
    exit 1
}

# Verify
if (-not (Wait-AccInstallIdle -Minutes $WaitMinutes -Reason 'after the installer ended')) {
    exit 5
}
$objAfter = Get-AccInstalledVersion
if (($null -eq $objAfter) -or ($objAfter.Version -lt $objTarget)) {
    $strAfter = 'not found'
    if ($null -ne $objAfter) {
        $strAfter = $objAfter.Version.ToString()
    }
    Write-AccLog -Level ERROR -Message ('Installed version after the update: {0}. Expected {1} or later.' -f $strAfter, $objTarget)
    exit 6
}
Write-AccLog -Level INFO -Message ('Installed version after the update: {0} ({1})' -f $objAfter.Version, $objAfter.Source)

if (@(1641, 3010) -contains $intCode) {
    Write-AccLog -Level INFO -Message 'Updated. A restart is required.'
    exit 3010
}
Write-AccLog -Level INFO -Message 'Updated.'
exit 0
