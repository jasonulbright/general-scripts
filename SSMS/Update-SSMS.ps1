#Requires -Version 5.1

# .SYNOPSIS
# Silently updates installed SQL Server Management Studio (SSMS) 21 and 22
# instances when the installer on hand is newer than the installed version.
#
# .DESCRIPTION
# The script finds every installed SSMS 21 and SSMS 22 instance with vswhere.exe
# (state.json files under %ProgramData%\Microsoft\VisualStudio\Packages\_Instances
# are the fallback). It finds the SSMS installers in -InstallerPath: one or more
# offline layout folders or vs_SSMS.exe files. It reads the version of each
# installer from the Catalog.json or ChannelManifest.json file of its layout.
# A bootstrapper with no layout files falls back to the product version of the
# vs_SSMS.exe file.
#
# For each instance, the script compares the installed version with the
# installer of the same major version. It does nothing when the installed
# version is the same or newer.
#
# Before the first update, the script makes sure that these settings exist:
#
#   1. The machine-wide policy value
#      HKLM\SOFTWARE\Policies\Microsoft\VisualStudio\Setup\RemoveOos = 1
#      (REG_DWORD). The Visual Studio Installer then removes out-of-support
#      components during updates. The script adds the value when it is missing
#      or has another value.
#   2. The per-instance update settings "remove out-of-support components" and
#      "add recommended components for installed workloads on update", set
#      with the installer command modifySettings --removeOos true
#      --includeRecommended true. The channel URI of the instance does not
#      change. Use -SkipUpdateSettings to skip this step.
#
# Then it runs the update silently:
#
#   vs_SSMS.exe update --installPath "<instance path>" --quiet --wait
#     --norestart --removeOos true [--noWeb] [--force]
#
# --noWeb is added when the installer is an offline layout. --force is added
# only with -Force. After an update with exit code 0, the script reads the
# installed version again and compares it with the installer version.
#
# The script writes a log file and returns an exit code.
#
# .PARAMETER InstallerPath
# One or more paths. Each path is an SSMS offline layout folder, a vs_SSMS.exe
# file, or a folder whose direct subfolders hold layouts (for example SSMS21\
# and SSMS22\). The default is the folder of this script.
#
# .PARAMETER LogPath
# The full path of the log file. The default is
# %windir%\Logs\Update-SSMS.log. The script appends to the file.
#
# .PARAMETER IncludePreview
# Also updates instances on a Preview channel. By default the script skips
# them.
#
# .PARAMETER SkipUpdateSettings
# Does not run modifySettings. The RemoveOos policy value and the --removeOos
# true update parameter still apply.
#
# .PARAMETER Force
# Stops the processes that run from the instance folder, then passes --force to
# the installer. Unsaved work in SSMS is lost.
#
# .EXAMPLE
# .\Update-SSMS.ps1
#
# # Uses the installers in the script folder and its direct subfolders.
#
# .EXAMPLE
# .\Update-SSMS.ps1 -InstallerPath '\\server\share\SSMS22_Layout', '\\server\share\SSMS21_Layout' -Force
#
# # Updates SSMS 21 and SSMS 22 from two layouts and closes SSMS if it runs.
#
# .EXAMPLE
# .\Update-SSMS.ps1 -WhatIf
#
# # Writes what the script would change, and changes nothing.
#
# .INPUTS
# None. You can't pipe objects to this script.
#
# .OUTPUTS
# None. The script writes to the log file and the host, and sets the process
# exit code:
#   0     All instances are current or were updated. Also when no SSMS 21 or
#         22 instance is installed.
#   2     No usable installer was found in -InstallerPath for an instance
#         that needs one, or the installer has no readable version.
#   740   The script does not run as an administrator.
#   3010  At least one update completed and needs a restart.
#   1603  A script error, or the installed version after an update does not
#         match the installer version.
#   Other The first failing exit code of vs_SSMS.exe or setup.exe, for
#         example 1001 (installer process runs), 1003 (SSMS is in use),
#         1618 (another installation runs) or 8006 (SSMS processes run).
#
# .NOTES
# Run in Windows PowerShell 5.1 or PowerShell 7, as an administrator, in a
# 64-bit or 32-bit process. All parameters must be named.
#
# Sources (Microsoft Learn):
#   https://learn.microsoft.com/visualstudio/install/configure-policies-for-enterprise-deployments
#   https://learn.microsoft.com/ssms/install/command-line-parameters
#   https://learn.microsoft.com/ssms/install/command-line-examples
#   https://learn.microsoft.com/ssms/install/create-offline
#   https://learn.microsoft.com/visualstudio/install/tools-for-managing-visual-studio-instances
#
# Version: 1.0.20261214.0

[CmdletBinding(SupportsShouldProcess = $true, PositionalBinding = $false)]
[OutputType([void])]
param (
    [ValidateNotNullOrEmpty()]
    [string[]]$InstallerPath,

    [ValidateNotNullOrEmpty()]
    [string]$LogPath = (Join-Path -Path $env:windir -ChildPath 'Logs\Update-SSMS.log'),

    [switch]$IncludePreview,

    [switch]$SkipUpdateSettings,

    [switch]$Force
)

Set-StrictMode -Version Latest

# Windows PowerShell 5.1 leaves $PSScriptRoot empty in a param() default when
# powershell.exe -File runs the script, so the default is set here.
if (-not $PSBoundParameters.ContainsKey('InstallerPath')) {
    $InstallerPath = @($PSScriptRoot)
}

$script:strProductId = 'Microsoft.VisualStudio.Product.SSMS'
$script:arrSupportedMajorVersions = @(21, 22)
$script:strPolicyKeyPath = 'SOFTWARE\Policies\Microsoft\VisualStudio\Setup'
$script:strPolicyValueName = 'RemoveOos'
$script:intPolicyValueData = 1
$script:strLogPath = $LogPath

#region Logging
function Write-UpdateLog {
    # .SYNOPSIS
    # Writes one line to the log file and to the information stream.
    #
    # .DESCRIPTION
    # Prefixes the message with a time stamp and the level, appends it to the
    # log file in UTF-8 without BOM, and writes it to the host. A Warning or
    # Error line also goes to the warning stream.
    #
    # .PARAMETER Message
    # The text of the line.
    #
    # .PARAMETER Level
    # Info, Warning or Error.
    #
    # .EXAMPLE
    # Write-UpdateLog -Message 'Start' -Level 'Info'
    #
    # .INPUTS
    # None.
    #
    # .OUTPUTS
    # None.
    #
    # .NOTES
    # Private helper of Update-SSMS.ps1. Not for use outside this script.
    #
    # Version: 1.0.20261214.0
    [CmdletBinding()]
    [OutputType([void])]
    param (
        [Parameter(Mandatory = $true)]
        [string]$Message,

        [ValidateSet('Info', 'Warning', 'Error')]
        [string]$Level = 'Info'
    )

    $strLine = '{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    try {
        $objEncoding = New-Object -TypeName System.Text.UTF8Encoding -ArgumentList $false
        [System.IO.File]::AppendAllText($script:strLogPath, ($strLine + [System.Environment]::NewLine), $objEncoding)
    } catch {
        # The log file is optional output; the host line below still shows the message.
        Write-Debug -Message ('Log write failed: {0}' -f $_.Exception.Message)
    }
    if ($Level -eq 'Info') {
        Write-Host $strLine
    } else {
        Write-Warning -Message $strLine
    }
}
#endregion Logging

#region Detection
function Get-SsmsInstance {
    # .SYNOPSIS
    # Gets the installed SSMS instances of the supported major versions.
    #
    # .DESCRIPTION
    # Runs vswhere.exe from the Visual Studio Installer folder with
    # -products Microsoft.VisualStudio.Product.SSMS -prerelease -all. When
    # vswhere.exe is missing or fails, reads the state.json file of each
    # instance under %ProgramData%\Microsoft\VisualStudio\Packages\_Instances.
    # Streams one object per instance with InstallationPath, Version (as
    # [version]), MajorVersion, ChannelId, ChannelUri and IsPreview.
    #
    # .EXAMPLE
    # $arrInstances = @(Get-SsmsInstance)
    #
    # .INPUTS
    # None.
    #
    # .OUTPUTS
    # [pscustomobject] One object per installed SSMS 21 or 22 instance.
    #
    # .NOTES
    # Private helper of Update-SSMS.ps1. Not for use outside this script.
    #
    # Version: 1.0.20261214.0
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param ()

    $arrRawInstances = $null
    $strInstallerFolder = Join-Path -Path ${env:ProgramFiles(x86)} -ChildPath 'Microsoft Visual Studio\Installer'
    $strVswherePath = Join-Path -Path $strInstallerFolder -ChildPath 'vswhere.exe'

    if (Test-Path -LiteralPath $strVswherePath -PathType Leaf) {
        try {
            $arrOutputLines = @(& $strVswherePath -products $script:strProductId -prerelease -all -format json -utf8)
            if ($LASTEXITCODE -eq 0) {
                $arrRawInstances = @((($arrOutputLines -join [System.Environment]::NewLine) | ConvertFrom-Json) | ForEach-Object -Process { $_ })
                $arrRawInstances = @($arrRawInstances | ForEach-Object -Process {
                        [pscustomobject]@{
                            InstallationPath = [string]$_.installationPath
                            InstallationVersion = [string]$_.installationVersion
                            ChannelId = [string]$_.channelId
                            ChannelUri = [string]$_.channelUri
                        }
                    })
                Write-UpdateLog -Message ('vswhere.exe found {0} SSMS instance(s).' -f $arrRawInstances.Count)
            } else {
                Write-UpdateLog -Message ('vswhere.exe returned exit code {0}. Using state.json files.' -f $LASTEXITCODE) -Level 'Warning'
                $arrRawInstances = $null
            }
        } catch {
            Write-UpdateLog -Message ('vswhere.exe failed: {0}. Using state.json files.' -f $_.Exception.Message) -Level 'Warning'
            $arrRawInstances = $null
        }
    } else {
        Write-UpdateLog -Message 'vswhere.exe is not installed. Using state.json files.'
    }

    if ($null -eq $arrRawInstances) {
        $arrRawInstances = @(Get-SsmsInstanceFromStateFile)
    }

    foreach ($objRaw in $arrRawInstances) {
        $objVersion = $null
        if (-not [version]::TryParse($objRaw.InstallationVersion, [ref]$objVersion)) {
            Write-UpdateLog -Message ('Instance "{0}" has no readable version ("{1}"). Skipped.' -f $objRaw.InstallationPath, $objRaw.InstallationVersion) -Level 'Warning'
            continue
        }
        if ($script:arrSupportedMajorVersions -notcontains $objVersion.Major) {
            Write-UpdateLog -Message ('Instance "{0}" is version {1}, not SSMS 21 or 22. Skipped.' -f $objRaw.InstallationPath, $objVersion)
            continue
        }
        [pscustomobject]@{
            InstallationPath = $objRaw.InstallationPath
            Version = $objVersion
            MajorVersion = $objVersion.Major
            ChannelId = $objRaw.ChannelId
            ChannelUri = $objRaw.ChannelUri
            IsPreview = ($objRaw.ChannelId -match 'Preview')
        }
    }
}


function Get-SsmsInstanceFromStateFile {
    # .SYNOPSIS
    # Reads the SSMS instances from the installer state.json files.
    #
    # .DESCRIPTION
    # Reads each %ProgramData%\Microsoft\VisualStudio\Packages\_Instances\*\state.json
    # file and streams the instances whose product id is
    # Microsoft.VisualStudio.Product.SSMS.
    #
    # .EXAMPLE
    # $arrRaw = @(Get-SsmsInstanceFromStateFile)
    #
    # .INPUTS
    # None.
    #
    # .OUTPUTS
    # [pscustomobject] InstallationPath, InstallationVersion, ChannelId and
    # ChannelUri as strings.
    #
    # .NOTES
    # Private helper of Update-SSMS.ps1. Not for use outside this script.
    #
    # Version: 1.0.20261214.0
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param ()

    $strInstancesFolder = Join-Path -Path $env:ProgramData -ChildPath 'Microsoft\VisualStudio\Packages\_Instances'
    if (-not (Test-Path -LiteralPath $strInstancesFolder -PathType Container)) {
        return
    }
    foreach ($objFolder in @(Get-ChildItem -LiteralPath $strInstancesFolder -Directory -ErrorAction SilentlyContinue)) {
        $strStatePath = Join-Path -Path $objFolder.FullName -ChildPath 'state.json'
        if (-not (Test-Path -LiteralPath $strStatePath -PathType Leaf)) {
            continue
        }
        try {
            $objState = [System.IO.File]::ReadAllText($strStatePath) | ConvertFrom-Json
        } catch {
            Write-UpdateLog -Message ('Cannot read "{0}": {1}' -f $strStatePath, $_.Exception.Message) -Level 'Warning'
            continue
        }
        $strProduct = ''
        if (($null -ne $objState.PSObject.Properties['product']) -and ($null -ne $objState.product) -and ($null -ne $objState.product.PSObject.Properties['id'])) {
            $strProduct = [string]$objState.product.id
        }
        if ($strProduct -ne $script:strProductId) {
            continue
        }
        $strChannelId = ''
        $strChannelUri = ''
        if ($null -ne $objState.PSObject.Properties['channelId']) {
            $strChannelId = [string]$objState.channelId
        }
        if ($null -ne $objState.PSObject.Properties['channelUri']) {
            $strChannelUri = [string]$objState.channelUri
        }
        [pscustomobject]@{
            InstallationPath = [string]$objState.installationPath
            InstallationVersion = [string]$objState.installationVersion
            ChannelId = $strChannelId
            ChannelUri = $strChannelUri
        }
    }
}


function Get-SsmsInstaller {
    # .SYNOPSIS
    # Finds the SSMS installers in the given paths and reads their versions.
    #
    # .DESCRIPTION
    # For each path: a vs_SSMS.exe file is used as is. A folder that holds
    # vs_SSMS.exe is a layout. Otherwise each direct subfolder that holds
    # vs_SSMS.exe is a layout. The version comes from info.buildVersion in
    # Catalog.json, then ChannelManifest.json, in the folder of vs_SSMS.exe.
    # With neither file, the product version of vs_SSMS.exe is used when its
    # major version is 21 or 22. Streams one object per installer with
    # BootstrapperPath, Version, MajorVersion, IsLayout and VersionSource.
    #
    # .PARAMETER Path
    # The paths to search.
    #
    # .EXAMPLE
    # $arrInstallers = @(Get-SsmsInstaller -Path 'D:\Content\SSMS')
    #
    # .INPUTS
    # None.
    #
    # .OUTPUTS
    # [pscustomobject] One object per installer with a readable version.
    #
    # .NOTES
    # Private helper of Update-SSMS.ps1. Not for use outside this script.
    #
    # Version: 1.0.20261214.0
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param (
        [Parameter(Mandatory = $true)]
        [string[]]$Path
    )

    $listBootstrappers = New-Object -TypeName 'System.Collections.Generic.List[string]'
    foreach ($strPath in $Path) {
        if (Test-Path -LiteralPath $strPath -PathType Leaf) {
            $listBootstrappers.Add((Resolve-Path -LiteralPath $strPath).ProviderPath)
            continue
        }
        if (-not (Test-Path -LiteralPath $strPath -PathType Container)) {
            Write-UpdateLog -Message ('Installer path "{0}" does not exist.' -f $strPath) -Level 'Warning'
            continue
        }
        $strFolder = (Resolve-Path -LiteralPath $strPath).ProviderPath
        $strDirect = Join-Path -Path $strFolder -ChildPath 'vs_SSMS.exe'
        if (Test-Path -LiteralPath $strDirect -PathType Leaf) {
            $listBootstrappers.Add($strDirect)
            continue
        }
        foreach ($objSubfolder in @(Get-ChildItem -LiteralPath $strFolder -Directory -ErrorAction SilentlyContinue)) {
            $strCandidate = Join-Path -Path $objSubfolder.FullName -ChildPath 'vs_SSMS.exe'
            if (Test-Path -LiteralPath $strCandidate -PathType Leaf) {
                $listBootstrappers.Add($strCandidate)
            }
        }
    }

    foreach ($strBootstrapper in $listBootstrappers) {
        $strLayoutFolder = Split-Path -Path $strBootstrapper -Parent
        $objVersion = $null
        $strSource = ''
        $boolIsLayout = $false
        foreach ($strManifestName in @('Catalog.json', 'ChannelManifest.json')) {
            $strManifestPath = Join-Path -Path $strLayoutFolder -ChildPath $strManifestName
            if (-not (Test-Path -LiteralPath $strManifestPath -PathType Leaf)) {
                continue
            }
            $boolIsLayout = $true
            try {
                $objManifest = [System.IO.File]::ReadAllText($strManifestPath) | ConvertFrom-Json
                $strBuildVersion = ''
                if (($null -ne $objManifest.PSObject.Properties['info']) -and ($null -ne $objManifest.info.PSObject.Properties['buildVersion'])) {
                    $strBuildVersion = [string]$objManifest.info.buildVersion
                }
                $objParsed = $null
                if ([version]::TryParse($strBuildVersion, [ref]$objParsed)) {
                    $objVersion = $objParsed
                    $strSource = $strManifestName
                    break
                }
                Write-UpdateLog -Message ('"{0}" has no readable info.buildVersion.' -f $strManifestPath) -Level 'Warning'
            } catch {
                Write-UpdateLog -Message ('Cannot read "{0}": {1}' -f $strManifestPath, $_.Exception.Message) -Level 'Warning'
            }
        }
        if ($null -eq $objVersion) {
            $strFileVersion = [System.Diagnostics.FileVersionInfo]::GetVersionInfo($strBootstrapper).ProductVersion
            $objParsed = $null
            if (($null -ne $strFileVersion) -and [version]::TryParse(($strFileVersion -replace '[^0-9\.].*$', ''), [ref]$objParsed) -and ($script:arrSupportedMajorVersions -contains $objParsed.Major)) {
                $objVersion = $objParsed
                $strSource = 'vs_SSMS.exe product version'
            }
        }
        if ($null -eq $objVersion) {
            Write-UpdateLog -Message ('Installer "{0}" has no readable SSMS 21 or 22 version. Skipped.' -f $strBootstrapper) -Level 'Warning'
            continue
        }
        Write-UpdateLog -Message ('Installer "{0}": version {1} (from {2}), layout: {3}.' -f $strBootstrapper, $objVersion, $strSource, $boolIsLayout)
        [pscustomobject]@{
            BootstrapperPath = $strBootstrapper
            Version = $objVersion
            MajorVersion = $objVersion.Major
            IsLayout = $boolIsLayout
            VersionSource = $strSource
        }
    }
}
#endregion Detection

#region Settings
function Set-RemoveOosPolicy {
    # .SYNOPSIS
    # Makes sure that the RemoveOos policy value is 1.
    #
    # .DESCRIPTION
    # Opens HKLM\SOFTWARE\Policies\Microsoft\VisualStudio\Setup in the 64-bit
    # registry view, so a 32-bit host writes the same key. Reads RemoveOos.
    # Writes 1 as REG_DWORD when the value is missing, has another type, or
    # has another value. Returns $true when the value is 1 at the end.
    #
    # .EXAMPLE
    # $boolPolicySet = Set-RemoveOosPolicy
    #
    # .INPUTS
    # None.
    #
    # .OUTPUTS
    # [bool] $true when the value is 1 at the end, or when -WhatIf skipped the
    # write. $false when the write failed.
    #
    # .NOTES
    # Private helper of Update-SSMS.ps1. Not for use outside this script.
    #
    # Version: 1.0.20261214.0
    [CmdletBinding(SupportsShouldProcess = $true)]
    [OutputType([bool])]
    param ()

    $strFullName = 'HKLM\{0}\{1}' -f $script:strPolicyKeyPath, $script:strPolicyValueName
    $objBaseKey = $null
    $objKey = $null
    try {
        $objView = [Microsoft.Win32.RegistryView]::Default
        if ([System.Environment]::Is64BitOperatingSystem) {
            $objView = [Microsoft.Win32.RegistryView]::Registry64
        }
        $objBaseKey = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, $objView)
        $objKey = $objBaseKey.OpenSubKey($script:strPolicyKeyPath, $false)
        $objCurrent = $null
        $objKind = $null
        if ($null -ne $objKey) {
            $objCurrent = $objKey.GetValue($script:strPolicyValueName, $null)
            if ($null -ne $objCurrent) {
                $objKind = $objKey.GetValueKind($script:strPolicyValueName)
            }
            $objKey.Close()
            $objKey = $null
        }
        if (($null -ne $objCurrent) -and ($objKind -eq [Microsoft.Win32.RegistryValueKind]::DWord) -and ([int]$objCurrent -eq $script:intPolicyValueData)) {
            Write-UpdateLog -Message ('{0} is already {1} (REG_DWORD).' -f $strFullName, $script:intPolicyValueData)
            return $true
        }
        if ($null -eq $objCurrent) {
            Write-UpdateLog -Message ('{0} is missing.' -f $strFullName)
        } else {
            Write-UpdateLog -Message ('{0} is {1} ({2}).' -f $strFullName, $objCurrent, $objKind)
        }
        if (-not $PSCmdlet.ShouldProcess($strFullName, ('Set to {0} (REG_DWORD)' -f $script:intPolicyValueData))) {
            return $true
        }
        $objKey = $objBaseKey.CreateSubKey($script:strPolicyKeyPath)
        $objKey.SetValue($script:strPolicyValueName, $script:intPolicyValueData, [Microsoft.Win32.RegistryValueKind]::DWord)
        $objKey.Flush()
        $objCheck = $objKey.GetValue($script:strPolicyValueName, $null)
        if (($null -ne $objCheck) -and ([int]$objCheck -eq $script:intPolicyValueData)) {
            Write-UpdateLog -Message ('{0} set to {1} (REG_DWORD).' -f $strFullName, $script:intPolicyValueData)
            return $true
        }
        Write-UpdateLog -Message ('{0} reads "{1}" after the write.' -f $strFullName, $objCheck) -Level 'Error'
        return $false
    } catch {
        Write-UpdateLog -Message ('Cannot set {0}: {1}' -f $strFullName, $_.Exception.Message) -Level 'Error'
        return $false
    } finally {
        if ($null -ne $objKey) {
            $objKey.Close()
        }
        if ($null -ne $objBaseKey) {
            $objBaseKey.Close()
        }
    }
}


function Invoke-InstallerProcess {
    # .SYNOPSIS
    # Runs an installer executable hidden and returns its exit code.
    #
    # .DESCRIPTION
    # Starts the file with the arguments, with %TEMP% as the working folder,
    # because the installer does not run from its own folder. Waits for the
    # process to end.
    #
    # .PARAMETER FilePath
    # The full path of the executable.
    #
    # .PARAMETER ArgumentList
    # The command line arguments, already quoted.
    #
    # .EXAMPLE
    # $intExitCode = Invoke-InstallerProcess -FilePath 'C:\Layout\vs_SSMS.exe' -ArgumentList 'update --quiet --wait'
    #
    # .INPUTS
    # None.
    #
    # .OUTPUTS
    # [int] The exit code of the process.
    #
    # .NOTES
    # Private helper of Update-SSMS.ps1. Not for use outside this script.
    #
    # Version: 1.0.20261214.0
    [CmdletBinding()]
    [OutputType([int])]
    param (
        [Parameter(Mandatory = $true)]
        [string]$FilePath,

        [Parameter(Mandatory = $true)]
        [string]$ArgumentList
    )

    Write-UpdateLog -Message ('Run: "{0}" {1}' -f $FilePath, $ArgumentList)
    $objProcess = Start-Process -FilePath $FilePath -ArgumentList $ArgumentList -WorkingDirectory ([System.IO.Path]::GetTempPath()) -WindowStyle Hidden -Wait -PassThru
    $intExitCode = [int]$objProcess.ExitCode
    Write-UpdateLog -Message ('Exit code: {0}' -f $intExitCode)
    return $intExitCode
}


function Set-SsmsUpdateSetting {
    # .SYNOPSIS
    # Sets the per-instance update settings with modifySettings.
    #
    # .DESCRIPTION
    # Runs the installed Visual Studio Installer setup.exe with
    # modifySettings --installPath <path> --newChannelUri <current channel URI>
    # --removeOos true --includeRecommended true --quiet. The channel URI is
    # the current one, so the update source of the instance does not change.
    #
    # .PARAMETER Instance
    # An instance object from Get-SsmsInstance.
    #
    # .EXAMPLE
    # $intExitCode = Set-SsmsUpdateSetting -Instance $objInstance
    #
    # .INPUTS
    # None.
    #
    # .OUTPUTS
    # [int] The exit code of setup.exe. -1 when setup.exe or the channel URI
    # is missing. 0 when -WhatIf skipped the step.
    #
    # .NOTES
    # Private helper of Update-SSMS.ps1. Not for use outside this script.
    #
    # Version: 1.0.20261214.0
    [CmdletBinding(SupportsShouldProcess = $true)]
    [OutputType([int])]
    param (
        [Parameter(Mandatory = $true)]
        [pscustomobject]$Instance
    )

    $strSetupPath = Join-Path -Path ${env:ProgramFiles(x86)} -ChildPath 'Microsoft Visual Studio\Installer\setup.exe'
    if (-not (Test-Path -LiteralPath $strSetupPath -PathType Leaf)) {
        Write-UpdateLog -Message ('"{0}" is missing. Update settings not changed.' -f $strSetupPath) -Level 'Warning'
        return -1
    }
    if ([string]::IsNullOrEmpty($Instance.ChannelUri)) {
        Write-UpdateLog -Message ('Instance "{0}" has no channel URI. Update settings not changed.' -f $Instance.InstallationPath) -Level 'Warning'
        return -1
    }
    $strArguments = 'modifySettings --installPath "{0}" --newChannelUri "{1}" --removeOos true --includeRecommended true --quiet' -f $Instance.InstallationPath, $Instance.ChannelUri
    if (-not $PSCmdlet.ShouldProcess($Instance.InstallationPath, ('setup.exe {0}' -f $strArguments))) {
        return 0
    }
    return (Invoke-InstallerProcess -FilePath $strSetupPath -ArgumentList $strArguments)
}
#endregion Settings

#region Main
$intExitCode = 0
try {
    $strLogFolder = Split-Path -Path $script:strLogPath -Parent
    if (-not [string]::IsNullOrEmpty($strLogFolder)) {
        [void][System.IO.Directory]::CreateDirectory($strLogFolder)
    }
    Write-UpdateLog -Message ('Update-SSMS 1.0.20261214.0 started. PowerShell {0}, 64-bit process: {1}.' -f $PSVersionTable.PSVersion, [System.Environment]::Is64BitProcess)

    $objPrincipal = New-Object -TypeName System.Security.Principal.WindowsPrincipal -ArgumentList ([System.Security.Principal.WindowsIdentity]::GetCurrent())
    if (-not $objPrincipal.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)) {
        Write-UpdateLog -Message 'The script must run as an administrator.' -Level 'Error'
        exit 740
    }

    $arrInstances = @(Get-SsmsInstance)
    if ($arrInstances.Count -eq 0) {
        Write-UpdateLog -Message 'No SSMS 21 or 22 instance is installed. Nothing to do.'
        exit 0
    }
    foreach ($objInstance in $arrInstances) {
        Write-UpdateLog -Message ('Installed: SSMS {0} version {1}, channel "{2}", path "{3}".' -f $objInstance.MajorVersion, $objInstance.Version, $objInstance.ChannelId, $objInstance.InstallationPath)
    }

    $arrInstallers = @(Get-SsmsInstaller -Path $InstallerPath)
    $boolPolicyDone = $false
    $boolRebootNeeded = $false
    $intFailureCode = 0

    foreach ($objInstance in $arrInstances) {
        if ($objInstance.IsPreview -and (-not $IncludePreview)) {
            Write-UpdateLog -Message ('"{0}" is on a Preview channel. Skipped (use -IncludePreview).' -f $objInstance.InstallationPath)
            continue
        }
        $arrMatching = @($arrInstallers | Where-Object -FilterScript { $_.MajorVersion -eq $objInstance.MajorVersion } | Sort-Object -Property 'Version' -Descending)
        if ($arrMatching.Count -eq 0) {
            Write-UpdateLog -Message ('No SSMS {0} installer found in "{1}". "{2}" not updated.' -f $objInstance.MajorVersion, ($InstallerPath -join '", "'), $objInstance.InstallationPath) -Level 'Error'
            if ($intFailureCode -eq 0) {
                $intFailureCode = 2
            }
            continue
        }
        $objInstaller = $arrMatching[0]
        if ($objInstance.Version -ge $objInstaller.Version) {
            Write-UpdateLog -Message ('"{0}" is current: installed {1}, installer {2}. No change.' -f $objInstance.InstallationPath, $objInstance.Version, $objInstaller.Version)
            continue
        }
        Write-UpdateLog -Message ('"{0}" needs an update: installed {1}, installer {2}.' -f $objInstance.InstallationPath, $objInstance.Version, $objInstaller.Version)

        if (-not $boolPolicyDone) {
            if (-not (Set-RemoveOosPolicy)) {
                Write-UpdateLog -Message 'The RemoveOos policy value is not set. The update still passes --removeOos true.' -Level 'Warning'
            }
            $boolPolicyDone = $true
        }

        if (-not $SkipUpdateSettings) {
            $intSettingsCode = Set-SsmsUpdateSetting -Instance $objInstance
            if ($intSettingsCode -ne 0) {
                Write-UpdateLog -Message ('modifySettings returned {0} for "{1}". The update continues.' -f $intSettingsCode, $objInstance.InstallationPath) -Level 'Warning'
            }
        }

        $strArguments = 'update --installPath "{0}" --quiet --wait --norestart --removeOos true' -f $objInstance.InstallationPath
        if ($objInstaller.IsLayout) {
            $strArguments = $strArguments + ' --noWeb'
        }
        if ($Force) {
            $strArguments = $strArguments + ' --force'
        }
        if (-not $PSCmdlet.ShouldProcess($objInstance.InstallationPath, ('"{0}" {1}' -f $objInstaller.BootstrapperPath, $strArguments))) {
            continue
        }
        if ($Force) {
            # The installer --force option leaves SSMS of another session running and then
            # only replaces its files at the next restart, so the processes are stopped here.
            $strPrefix = $objInstance.InstallationPath.TrimEnd('\') + '\'
            foreach ($objRunning in @(Get-Process -ErrorAction SilentlyContinue | Where-Object -FilterScript { $_.Path -and $_.Path.StartsWith($strPrefix, [System.StringComparison]::OrdinalIgnoreCase) })) {
                Write-UpdateLog -Message ('Stopping {0} (process id {1}).' -f $objRunning.ProcessName, $objRunning.Id)
                Stop-Process -Id $objRunning.Id -Force -ErrorAction SilentlyContinue
            }
        }

        $intUpdateCode = Invoke-InstallerProcess -FilePath $objInstaller.BootstrapperPath -ArgumentList $strArguments

        if (($intUpdateCode -eq 3010) -or ($intUpdateCode -eq 1641)) {
            Write-UpdateLog -Message ('"{0}" updated. A restart is needed.' -f $objInstance.InstallationPath)
            $boolRebootNeeded = $true
            continue
        }
        if ($intUpdateCode -ne 0) {
            Write-UpdateLog -Message ('Update of "{0}" failed with exit code {1}. See the ssms_bootstrapper, ssms_client and ssms_setup logs in %TEMP%.' -f $objInstance.InstallationPath, $intUpdateCode) -Level 'Error'
            if ($intFailureCode -eq 0) {
                $intFailureCode = $intUpdateCode
            }
            continue
        }

        $objAfter = @(Get-SsmsInstance | Where-Object -FilterScript { $_.InstallationPath -eq $objInstance.InstallationPath })
        if (($objAfter.Count -eq 1) -and ($objAfter[0].Version -ge $objInstaller.Version)) {
            Write-UpdateLog -Message ('"{0}" is now version {1}.' -f $objInstance.InstallationPath, $objAfter[0].Version)
        } else {
            $strAfterVersion = 'unknown'
            if ($objAfter.Count -ge 1) {
                $strAfterVersion = [string]$objAfter[0].Version
            }
            Write-UpdateLog -Message ('"{0}" reads version {1} after the update, expected {2}.' -f $objInstance.InstallationPath, $strAfterVersion, $objInstaller.Version) -Level 'Error'
            if ($intFailureCode -eq 0) {
                $intFailureCode = 1603
            }
        }
    }

    if ($intFailureCode -ne 0) {
        $intExitCode = $intFailureCode
    } elseif ($boolRebootNeeded) {
        $intExitCode = 3010
    } else {
        $intExitCode = 0
    }
} catch {
    Write-UpdateLog -Message ('Script error: {0}' -f $_.Exception.Message) -Level 'Error'
    $intExitCode = 1603
}
Write-UpdateLog -Message ('Update-SSMS ended with exit code {0}.' -f $intExitCode)
exit $intExitCode
#endregion Main
