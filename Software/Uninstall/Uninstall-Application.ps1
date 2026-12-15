#Requires -Version 5.1

# .SYNOPSIS
# Finds an application in Add or Remove Programs by name and version, and
# uninstalls it silently.
#
# .DESCRIPTION
# The script reads the uninstall registry entries (the entries that Add or
# Remove Programs shows) and selects the entries that match -Name, the version
# filters and -Publisher. It then builds a silent uninstall command for each
# selected entry, runs it, waits for the uninstaller and every process that the
# uninstaller starts, and checks that the entry is gone.
#
# Registry locations that the script reads:
#
#   HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall, 64-bit view
#   HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall, 32-bit view
#     (WOW6432Node)
#   HKCU\Software\Microsoft\Windows\CurrentVersion\Uninstall of the current
#     user. When the script runs as SYSTEM, it reads this key in every loaded
#     user hive under HKEY_USERS instead.
#
# By default the script skips entries that are part of another product:
# SystemComponent = 1, a ParentKeyName value, or a ReleaseType of Update,
# Hotfix or Security Update. Use -IncludeSystemComponent to select them.
#
# How the command is built (-InstallerType Auto):
#
#   1. Windows Installer (MSI). The key name or the UninstallString holds the
#      product code, and WindowsInstaller = 1 or the UninstallString starts
#      msiexec. The command is always
#        msiexec.exe /x {ProductCode} /qn /norestart REBOOT=ReallySuppress
#          /l*v "<log>"
#      also when the UninstallString says /I (modify).
#   2. QuietUninstallString. The script runs it as written.
#   3. UninstallString with silent switches for the detected installer:
#        Inno Setup     /VERYSILENT /SUPPRESSMSGBOXES /NORESTART /LOG="<log>"
#        NSIS           /S
#        WiX Burn       /uninstall /quiet /norestart /log "<log>"
#        InstallShield  -s -f2"<log>" (InstallScript needs a response file:
#                       add -f1"<file.iss>" with -Arguments)
#        Squirrel       --uninstall -s
#      The script adds a switch only when the command does not have it.
#      The installer type comes from the registry values of the entry first
#      (for example a key name that ends in _is1, or BundleCachePath), then
#      from marker text in the uninstaller file.
#   4. Any other EXE. The script does not guess switches. It stops with exit
#      code 9002, unless -Arguments gives the switches.
#
# -Arguments adds text to the command (-ArgumentMode Append, the default) or
# replaces the arguments (-ArgumentMode Replace). For MSI, Replace keeps
# "/x {ProductCode}" and replaces the default switches.
#
# When more than one entry matches, the script stops with exit code 9001 and
# lists the entries. Use -All to uninstall every match, or narrow the filters.
#
# .PARAMETER Name
# The DisplayName to find. Wildcards (* ? [ ]) are allowed. Without
# wildcards, the name must match the whole DisplayName. The match ignores
# case.
#
# .PARAMETER ExactName
# Treats -Name as literal text. Use it for a DisplayName that holds [ or ].
#
# .PARAMETER Version
# The DisplayVersion to find. With wildcards, the script compares the text.
# Without wildcards, the version matches when the text is equal, or when both
# values are version numbers that are equal (1.2 equals 1.2.0.0). A value with
# other text, such as 1.2-beta, or with more than four groups is not a version
# number here.
#
# .PARAMETER MinimumVersion
# Selects entries with a DisplayVersion equal to or higher than this version.
# An entry whose DisplayVersion is not a version number does not match.
#
# .PARAMETER MaximumVersion
# Selects entries with a DisplayVersion equal to or lower than this version.
# An entry whose DisplayVersion is not a version number does not match.
#
# .PARAMETER Publisher
# The Publisher to find. Wildcards are allowed. The match ignores case.
#
# .PARAMETER Scope
# All (default): machine entries and the entries of the current user (as
# SYSTEM: of every loaded user hive). Machine: only HKLM. User: only the user
# entries.
#
# .PARAMETER IncludeSystemComponent
# Also selects entries that are part of another product (SystemComponent = 1,
# ParentKeyName, or a ReleaseType of an update).
#
# .PARAMETER All
# Uninstalls every matching entry. Without -All, the script uninstalls only
# when exactly one entry matches.
#
# .PARAMETER ListOnly
# Lists the matching entries and the command for each one. Runs nothing.
#
# .PARAMETER Arguments
# Text to add to the uninstall command, or to use in place of its arguments.
# See -ArgumentMode.
#
# .PARAMETER ArgumentMode
# Append (default): -Arguments goes after the command that the script builds.
# Replace: -Arguments replaces all arguments after the uninstaller path. For
# MSI, the command keeps "/x {ProductCode}" and -Arguments replaces the
# default switches.
#
# .PARAMETER InstallerType
# Auto (default) detects the installer type. Msi, Inno, Nsis, Burn,
# InstallShield or Squirrel forces that type and its switches, also when a
# QuietUninstallString exists. Exe runs the UninstallString with no added
# switches (use -Arguments).
#
# .PARAMETER TimeoutMinutes
# The time to wait for the uninstaller and its child processes. The default
# is 30. At the timeout the script stops waiting, leaves the processes
# running and returns 1460.
#
# .PARAMETER LogFolder
# The folder for the script log (Uninstall-Application.log) and the installer
# logs. The default is %windir%\Logs\Uninstall-Application for an
# administrator, otherwise %TEMP%\Uninstall-Application.
#
# .PARAMETER FailIfNotFound
# Returns 1605 when no entry matches. Without it, no match returns 0.
#
# .EXAMPLE
# .\Uninstall-Application.ps1 -Name '7-Zip*' -Version '24.09'
#
# # Uninstalls 7-Zip 24.09. For the MSI build the command is
# # msiexec.exe /x {ProductCode} /qn /norestart REBOOT=ReallySuppress /l*v.
#
# .EXAMPLE
# .\Uninstall-Application.ps1 -Name 'Notepad++*' -ListOnly
#
# # Lists every Notepad++ entry, its scope and view, the installer type and
# # the command that the script would run.
#
# .EXAMPLE
# .\Uninstall-Application.ps1 -Name 'Java 8 Update*' -MaximumVersion '8.0.4310' -All
#
# # Uninstalls every Java 8 entry up to version 8.0.4310.
#
# .EXAMPLE
# .\Uninstall-Application.ps1 -Name 'Contoso Agent' -Arguments 'IGNOREDEPENDENCIES=ALL'
#
# # Adds a Windows Installer property to the msiexec command.
#
# .EXAMPLE
# .\Uninstall-Application.ps1 -Name 'Legacy Tool' -Arguments '-s -f1"C:\Temp\uninstall.iss"'
#
# # Adds an InstallShield response file to the default -s switch.
#
# .EXAMPLE
# .\Uninstall-Application.ps1 -Name 'Vendor App' -Arguments '/quiet /noreboot' -ArgumentMode Replace
#
# # Runs the uninstaller of the UninstallString with only these arguments.
#
# .INPUTS
# None. You can't pipe objects to this script.
#
# .OUTPUTS
# [pscustomobject] One object for each selected entry: DisplayName,
# DisplayVersion, Publisher, Scope, View, KeyPath, InstallerType, Command,
# ExitCode, Result, Removed. With -ListOnly, Result is Listed.
#
# The script sets the process exit code:
#   0     Every selected entry is removed. Also: no entry matched (without
#         -FailIfNotFound), -ListOnly, -WhatIf, and an MSI that returned 1605
#         after its entry is gone.
#   1605  No entry matched and -FailIfNotFound is set. Or msiexec returned
#         1605 and the entry is still present (a stale entry; see
#         Windows\Registry\Remove-AppRegistryEntries.ps1).
#   1641  The uninstall succeeded and the installer started a restart.
#   3010  The uninstall succeeded and a restart is needed.
#   740   The script does not run as an administrator and a selected entry
#         needs it (a machine entry, or another user's entry).
#   1460  The uninstaller still runs at the timeout.
#   1603  A script error.
#   9001  More than one entry matched and -All is not set. Nothing ran.
#   9002  The script cannot build a silent command for an entry: an EXE of
#         unknown type with no QuietUninstallString and no -Arguments, a
#         ClickOnce entry, a missing uninstaller file, or an entry of another
#         user.
#   9003  The uninstaller returned 0 but the entry is still present.
#   Other The exit code of the uninstaller.
# With -All, the exit code is the first failure. With no failure it is 1641,
# 3010 or 0, in that order.
#
# .NOTES
# Run in Windows PowerShell 5.1 or PowerShell 7, in a 64-bit or 32-bit
# process. A machine entry needs an administrator. A user entry runs in the
# context of that user. When the script runs as SYSTEM, it lists the entries
# of other users but never uninstalls them. The user writes the uninstall
# command of such an entry, so it would let that user run code as SYSTEM. A
# per-user MSI product is also managed in the context of its user. To
# uninstall it, run the script as that user. All parameters must be named.
#
# The script waits for the uninstaller and for every process that it starts.
# NSIS, Inno Setup and WiX Burn uninstallers start a copy of themselves and
# the first process ends at once. For these the exit code of the first
# process does not show the result, so the script checks the entry after the
# run.
#
# Sources (Microsoft Learn):
#   https://learn.microsoft.com/windows/win32/msi/command-line-options
#   https://learn.microsoft.com/windows/win32/msi/standard-installer-command-line-options
#   https://learn.microsoft.com/windows-server/administration/windows-commands/msiexec
#   https://learn.microsoft.com/windows/win32/msi/uninstall-registry-key
#   https://learn.microsoft.com/windows/win32/msi/reboot
#   https://learn.microsoft.com/windows/win32/debug/system-error-codes
#
# Version: 1.0.20261214.0

[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Medium', PositionalBinding = $false)]
[OutputType([pscustomobject])]
param (
    [Parameter(Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string]$Name,

    [switch]$ExactName,

    [ValidateNotNullOrEmpty()]
    [string]$Version,

    [ValidateNotNullOrEmpty()]
    [string]$MinimumVersion,

    [ValidateNotNullOrEmpty()]
    [string]$MaximumVersion,

    [ValidateNotNullOrEmpty()]
    [string]$Publisher,

    [ValidateSet('All', 'Machine', 'User')]
    [string]$Scope = 'All',

    [switch]$IncludeSystemComponent,

    [switch]$All,

    [switch]$ListOnly,

    [ValidateNotNullOrEmpty()]
    [string]$Arguments,

    [ValidateSet('Append', 'Replace')]
    [string]$ArgumentMode = 'Append',

    [ValidateSet('Auto', 'Msi', 'Inno', 'Nsis', 'Burn', 'InstallShield', 'Squirrel', 'Exe')]
    [string]$InstallerType = 'Auto',

    [ValidateRange(1, 1440)]
    [int]$TimeoutMinutes = 30,

    [ValidateNotNullOrEmpty()]
    [string]$LogFolder,

    [switch]$FailIfNotFound
)

Set-StrictMode -Version Latest

$script:strUninstallSubKey = 'Software\Microsoft\Windows\CurrentVersion\Uninstall'
$script:strProductCodePattern = '\{[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}\}'
$script:strUserSidPattern = '^S-1-(?:5-21|12-1)-[0-9-]+$'
$script:intExitAmbiguous = 9001
$script:intExitNoCommand = 9002
$script:intExitStillPresent = 9003
$script:strLogFile = ''

#region Logging
function Write-UninstallLog {
    # .SYNOPSIS
    # Writes one line to the log file and to the console.
    #
    # .DESCRIPTION
    # Prefixes the message with a time stamp and the level, and appends it to
    # the log file as ASCII-safe UTF-8 without BOM. A Warning line also goes to
    # the warning stream. A log file that cannot be written does not stop the
    # script.
    #
    # .PARAMETER Message
    # The text of the line.
    #
    # .PARAMETER Level
    # Info, Warning or Error.
    #
    # .EXAMPLE
    # Write-UninstallLog -Message 'Started.'
    #
    # # Writes "<time> [Info] Started." to the log and the console.
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # None.
    #
    # .NOTES
    # PRIVATE/INTERNAL HELPER. Not part of the public API surface. Parameters,
    # return shape, and positional contract may change without notice.
    #
    # Positional parameters: none.
    #
    # Version: 1.0.20261214.0
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([void])]
    param (
        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$Message,

        [ValidateSet('Info', 'Warning', 'Error')]
        [string]$Level = 'Info'
    )

    $strLine = '{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    if (-not [string]::IsNullOrEmpty($script:strLogFile)) {
        try {
            [System.IO.File]::AppendAllText($script:strLogFile, ($strLine + [System.Environment]::NewLine), (New-Object -TypeName System.Text.UTF8Encoding -ArgumentList $false))
        } catch {
            # A log file that cannot be written must not stop the uninstall.
            Write-Debug -Message ('Log write failed: {0}' -f $_.Exception.Message)
        }
    }
    if ($Level -eq 'Warning') {
        Write-Warning -Message $Message
    } elseif ($Level -eq 'Error') {
        Write-Host $strLine -ForegroundColor Red
    } else {
        Write-Host $strLine
    }
}
#endregion Logging

#region Environment
function Test-UninstallAdministrator {
    # .SYNOPSIS
    # Tests whether the process runs as an administrator.
    #
    # .DESCRIPTION
    # Reads the Windows identity of the process and checks the built-in
    # Administrators role.
    #
    # .EXAMPLE
    # $boolAdministrator = Test-UninstallAdministrator
    #
    # # $true in an elevated process.
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [bool] $true when the process is elevated.
    #
    # .NOTES
    # PRIVATE/INTERNAL HELPER. Not part of the public API surface. Parameters,
    # return shape, and positional contract may change without notice.
    #
    # Positional parameters: none.
    #
    # Version: 1.0.20261214.0
    [CmdletBinding()]
    [OutputType([bool])]
    param ()

    $objIdentity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
    $objPrincipal = New-Object -TypeName System.Security.Principal.WindowsPrincipal -ArgumentList $objIdentity
    return $objPrincipal.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-UninstallCurrentSid {
    # .SYNOPSIS
    # Returns the SID of the account that runs the process.
    #
    # .DESCRIPTION
    # Reads the Windows identity of the process.
    #
    # .EXAMPLE
    # $strSid = Get-UninstallCurrentSid
    #
    # # S-1-5-18 when the script runs as SYSTEM.
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [string] The SID.
    #
    # .NOTES
    # PRIVATE/INTERNAL HELPER. Not part of the public API surface. Parameters,
    # return shape, and positional contract may change without notice.
    #
    # Positional parameters: none.
    #
    # Version: 1.0.20261214.0
    [CmdletBinding()]
    [OutputType([string])]
    param ()

    return [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
}

function Get-UninstallSafeFileName {
    # .SYNOPSIS
    # Makes a short file name part from a display name and version.
    #
    # .DESCRIPTION
    # Replaces every character that is not a letter, a digit, a dot or a hyphen
    # with an underscore, and cuts the result at 60 characters.
    #
    # .PARAMETER Text
    # The text to convert.
    #
    # .EXAMPLE
    # Get-UninstallSafeFileName -Text '7-Zip 24.09 (x64)'
    #
    # # 7-Zip_24.09__x64_
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [string] The file name part.
    #
    # .NOTES
    # PRIVATE/INTERNAL HELPER. Not part of the public API surface. Parameters,
    # return shape, and positional contract may change without notice.
    #
    # Positional parameters: none.
    #
    # Version: 1.0.20261214.0
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([string])]
    param (
        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$Text
    )

    $strSafe = [regex]::Replace($Text, '[^A-Za-z0-9.\-]', '_')
    if ($strSafe.Length -gt 60) {
        $strSafe = $strSafe.Substring(0, 60)
    }
    if ($strSafe.Length -eq 0) {
        $strSafe = 'app'
    }
    return $strSafe
}
#endregion Environment

#region Matching
function ConvertTo-UninstallVersion {
    # .SYNOPSIS
    # Converts version text to a four-part [version], or $null.
    #
    # .DESCRIPTION
    # Takes the leading number groups of the text (a leading "v" is ignored,
    # a comma counts as a dot), keeps at most four groups and fills the
    # missing groups with 0. "24.09" becomes 24.9.0.0. Text with no leading
    # number gives $null. With -Whole, text before or after the version number
    # (a suffix, or a fifth group) also gives $null.
    #
    # .PARAMETER Text
    # The version text, for example a DisplayVersion.
    #
    # .PARAMETER Whole
    # Requires the whole text to be a version number of one to four groups.
    #
    # .EXAMPLE
    # ConvertTo-UninstallVersion -Text '8.0.4310.11 (build 7)'
    #
    # # 8.0.4310.11
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [version] The version, or $null when the text is not a version number.
    #
    # .NOTES
    # PRIVATE/INTERNAL HELPER. Not part of the public API surface. Parameters,
    # return shape, and positional contract may change without notice.
    #
    # Positional parameters: none.
    #
    # Version: 1.0.20261214.0
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([version])]
    param (
        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$Text,

        [switch]$Whole
    )

    $strPattern = '^\s*[vV]?(?<number>\d+(?:[.,]\d+){0,3})'
    if ($Whole) {
        $strPattern += '\s*$'
    }
    $objMatch = [regex]::Match($Text, $strPattern)
    if (-not $objMatch.Success) {
        return $null
    }
    $arrPart = @($objMatch.Groups['number'].Value.Replace(',', '.').Split('.'))
    $listPart = New-Object -TypeName 'System.Collections.Generic.List[int]'
    foreach ($strPart in $arrPart) {
        $intPart = 0
        if (-not [int]::TryParse($strPart, [ref]$intPart)) {
            return $null
        }
        $listPart.Add($intPart)
    }
    while ($listPart.Count -lt 4) {
        $listPart.Add(0)
    }
    return (New-Object -TypeName System.Version -ArgumentList $listPart[0], $listPart[1], $listPart[2], $listPart[3])
}

function Test-UninstallEntryMatch {
    # .SYNOPSIS
    # Tests whether an uninstall entry matches the script filters.
    #
    # .DESCRIPTION
    # Applies -Name (wildcard or literal), -Version, -MinimumVersion,
    # -MaximumVersion and -Publisher of the script. All filters that are set
    # must match. The hidden-entry rule is applied by the caller.
    #
    # .PARAMETER Entry
    # An entry from Get-UninstallEntry.
    #
    # .EXAMPLE
    # Test-UninstallEntryMatch -Entry $objEntry
    #
    # # $true when the entry matches every filter.
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [bool] $true when the entry matches.
    #
    # .NOTES
    # PRIVATE/INTERNAL HELPER. Not part of the public API surface. Parameters,
    # return shape, and positional contract may change without notice.
    #
    # Positional parameters: none.
    #
    # Version: 1.0.20261214.0
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([bool])]
    param (
        [Parameter(Mandatory = $true)]
        [pscustomobject]$Entry
    )

    if ($ExactName) {
        if (-not [string]::Equals($Entry.DisplayName, $Name.Trim(), [System.StringComparison]::OrdinalIgnoreCase)) {
            return $false
        }
    } elseif ($Entry.DisplayName -notlike $Name.Trim()) {
        return $false
    }

    if (-not [string]::IsNullOrEmpty($Publisher)) {
        if ($Entry.Publisher -notlike $Publisher.Trim()) {
            return $false
        }
    }

    if (-not [string]::IsNullOrEmpty($Version)) {
        $strWanted = $Version.Trim()
        if ([System.Management.Automation.WildcardPattern]::ContainsWildcardCharacters($strWanted)) {
            if ($Entry.DisplayVersion -notlike $strWanted) {
                return $false
            }
        } elseif (-not [string]::Equals($Entry.DisplayVersion, $strWanted, [System.StringComparison]::OrdinalIgnoreCase)) {
            $versionWanted = ConvertTo-UninstallVersion -Text $strWanted -Whole
            $versionEntry = ConvertTo-UninstallVersion -Text $Entry.DisplayVersion -Whole
            if ($null -eq $versionWanted -or $null -eq $versionEntry -or $versionWanted -ne $versionEntry) {
                return $false
            }
        }
    }

    if (-not [string]::IsNullOrEmpty($MinimumVersion) -or -not [string]::IsNullOrEmpty($MaximumVersion)) {
        $versionEntry = ConvertTo-UninstallVersion -Text $Entry.DisplayVersion
        if ($null -eq $versionEntry) {
            Write-Debug -Message ('Version range: "{0}" has no version number.' -f $Entry.DisplayVersion)
            return $false
        }
        if (-not [string]::IsNullOrEmpty($MinimumVersion) -and $versionEntry -lt $script:versionMinimum) {
            return $false
        }
        if (-not [string]::IsNullOrEmpty($MaximumVersion) -and $versionEntry -gt $script:versionMaximum) {
            return $false
        }
    }
    return $true
}

function Test-UninstallEntryHidden {
    # .SYNOPSIS
    # Tests whether an entry is part of another product.
    #
    # .DESCRIPTION
    # An entry is hidden when SystemComponent is 1, when it has a ParentKeyName
    # value, or when its ReleaseType is Update, Hotfix or Security Update. Add
    # or Remove Programs does not list such an entry as a separate program.
    #
    # .PARAMETER Entry
    # An entry from Get-UninstallEntry.
    #
    # .EXAMPLE
    # Test-UninstallEntryHidden -Entry $objEntry
    #
    # # $true for an update entry.
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [bool] $true when the entry is hidden.
    #
    # .NOTES
    # PRIVATE/INTERNAL HELPER. Not part of the public API surface. Parameters,
    # return shape, and positional contract may change without notice.
    #
    # Positional parameters: none.
    #
    # Version: 1.0.20261214.0
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([bool])]
    param (
        [Parameter(Mandatory = $true)]
        [pscustomobject]$Entry
    )

    if ($Entry.SystemComponent -eq 1) {
        return $true
    }
    if (-not [string]::IsNullOrEmpty($Entry.ParentKeyName)) {
        return $true
    }
    if (@('Update', 'Hotfix', 'Security Update') -contains $Entry.ReleaseType) {
        return $true
    }
    return $false
}
#endregion Matching

#region Registry
function Get-UninstallRegistryText {
    # .SYNOPSIS
    # Reads one registry value of a key as trimmed text.
    #
    # .DESCRIPTION
    # Returns an empty string when the value does not exist. REG_EXPAND_SZ
    # values come back expanded. A REG_MULTI_SZ value is joined with spaces.
    #
    # .PARAMETER Key
    # The open registry key.
    #
    # .PARAMETER ValueName
    # The value name.
    #
    # .EXAMPLE
    # Get-UninstallRegistryText -Key $objKey -ValueName 'DisplayName'
    #
    # # 7-Zip 24.09 (x64 edition)
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [string] The value text, or an empty string.
    #
    # .NOTES
    # PRIVATE/INTERNAL HELPER. Not part of the public API surface. Parameters,
    # return shape, and positional contract may change without notice.
    #
    # Positional parameters: none.
    #
    # Version: 1.0.20261214.0
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([string])]
    param (
        [Parameter(Mandatory = $true)]
        [Microsoft.Win32.RegistryKey]$Key,

        [Parameter(Mandatory = $true)]
        [string]$ValueName
    )

    $objValue = $Key.GetValue($ValueName, $null)
    if ($null -eq $objValue) {
        return ''
    }
    if ($objValue -is [array]) {
        return ((@($objValue) -join ' ').Trim())
    }
    return ([string]$objValue).Trim()
}

function Get-UninstallRegistryNumber {
    # .SYNOPSIS
    # Reads one registry value of a key as an integer.
    #
    # .DESCRIPTION
    # Returns 0 when the value does not exist or is not a number.
    #
    # .PARAMETER Key
    # The open registry key.
    #
    # .PARAMETER ValueName
    # The value name.
    #
    # .EXAMPLE
    # Get-UninstallRegistryNumber -Key $objKey -ValueName 'WindowsInstaller'
    #
    # # 1
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [int] The value, or 0.
    #
    # .NOTES
    # PRIVATE/INTERNAL HELPER. Not part of the public API surface. Parameters,
    # return shape, and positional contract may change without notice.
    #
    # Positional parameters: none.
    #
    # Version: 1.0.20261214.0
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([int])]
    param (
        [Parameter(Mandatory = $true)]
        [Microsoft.Win32.RegistryKey]$Key,

        [Parameter(Mandatory = $true)]
        [string]$ValueName
    )

    $objValue = $Key.GetValue($ValueName, $null)
    $intValue = 0
    if ($null -ne $objValue -and [int]::TryParse(([string]$objValue).Trim(), [ref]$intValue)) {
        return $intValue
    }
    return 0
}

function Get-UninstallRoot {
    # .SYNOPSIS
    # Lists the uninstall registry keys that the script reads for -Scope.
    #
    # .DESCRIPTION
    # Machine: HKLM in the 64-bit and the 32-bit view (one view on a 32-bit
    # operating system). User: HKCU of the current user, or, when the process
    # runs as SYSTEM, every loaded user hive under HKEY_USERS.
    #
    # .EXAMPLE
    # $arrRoot = @(Get-UninstallRoot)
    #
    # # Three roots for a normal user on a 64-bit system with -Scope All.
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [pscustomobject] Properties Hive, View, Label, SubKeyPath, Scope, UserSid.
    #
    # .NOTES
    # PRIVATE/INTERNAL HELPER. Not part of the public API surface. Parameters,
    # return shape, and positional contract may change without notice.
    #
    # Positional parameters: none.
    #
    # Version: 1.0.20261214.0
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param ()

    if ($Scope -ne 'User') {
        if ([System.Environment]::Is64BitOperatingSystem) {
            [pscustomobject]@{ Hive = [Microsoft.Win32.RegistryHive]::LocalMachine; View = [Microsoft.Win32.RegistryView]::Registry64; Label = '64-bit'; SubKeyPath = $script:strUninstallSubKey; Scope = 'Machine'; UserSid = '' }
            [pscustomobject]@{ Hive = [Microsoft.Win32.RegistryHive]::LocalMachine; View = [Microsoft.Win32.RegistryView]::Registry32; Label = '32-bit'; SubKeyPath = $script:strUninstallSubKey; Scope = 'Machine'; UserSid = '' }
        } else {
            [pscustomobject]@{ Hive = [Microsoft.Win32.RegistryHive]::LocalMachine; View = [Microsoft.Win32.RegistryView]::Default; Label = '32-bit'; SubKeyPath = $script:strUninstallSubKey; Scope = 'Machine'; UserSid = '' }
        }
    }
    if ($Scope -eq 'Machine') {
        return
    }
    if (-not $script:boolSystem) {
        [pscustomobject]@{ Hive = [Microsoft.Win32.RegistryHive]::CurrentUser; View = [Microsoft.Win32.RegistryView]::Default; Label = 'User'; SubKeyPath = $script:strUninstallSubKey; Scope = 'User'; UserSid = $script:strCurrentSid }
        return
    }
    $objUsers = $null
    try {
        $objUsers = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::Users, [Microsoft.Win32.RegistryView]::Default)
        foreach ($strSid in @($objUsers.GetSubKeyNames())) {
            if ($strSid -notmatch $script:strUserSidPattern) {
                continue
            }
            [pscustomobject]@{ Hive = [Microsoft.Win32.RegistryHive]::Users; View = [Microsoft.Win32.RegistryView]::Default; Label = 'User'; SubKeyPath = ('{0}\{1}' -f $strSid, $script:strUninstallSubKey); Scope = 'User'; UserSid = $strSid }
        }
    } finally {
        if ($null -ne $objUsers) {
            $objUsers.Dispose()
        }
    }
}

function Get-UninstallEntry {
    # .SYNOPSIS
    # Reads every uninstall entry under the roots of Get-UninstallRoot.
    #
    # .DESCRIPTION
    # Returns one object for each subkey that has a DisplayName. A key that
    # cannot be read is skipped with a debug message.
    #
    # .EXAMPLE
    # $arrEntry = @(Get-UninstallEntry)
    #
    # # Every entry with a DisplayName.
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [pscustomobject] Properties DisplayName, DisplayVersion, Publisher,
    # Scope, View, UserSid, IsOtherUser, KeyName, KeyPath, Hive, RegistryView,
    # SubKeyPath, UninstallString, QuietUninstallString, WindowsInstaller,
    # SystemComponent, ParentKeyName, ReleaseType, InstallLocation,
    # ValueNames.
    #
    # .NOTES
    # PRIVATE/INTERNAL HELPER. Not part of the public API surface. Parameters,
    # return shape, and positional contract may change without notice.
    #
    # Positional parameters: none.
    #
    # Version: 1.0.20261214.0
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param ()

    foreach ($objRoot in @(Get-UninstallRoot)) {
        $objBase = $null
        $objUninstall = $null
        try {
            $objBase = [Microsoft.Win32.RegistryKey]::OpenBaseKey($objRoot.Hive, $objRoot.View)
            $objUninstall = $objBase.OpenSubKey($objRoot.SubKeyPath, $false)
            if ($null -eq $objUninstall) {
                continue
            }
            $strHiveText = 'HKLM'
            if ($objRoot.Hive -eq [Microsoft.Win32.RegistryHive]::CurrentUser) {
                $strHiveText = 'HKCU'
            } elseif ($objRoot.Hive -eq [Microsoft.Win32.RegistryHive]::Users) {
                $strHiveText = 'HKU'
            }
            foreach ($strKeyName in @($objUninstall.GetSubKeyNames())) {
                $objKey = $null
                try {
                    $objKey = $objUninstall.OpenSubKey($strKeyName, $false)
                    if ($null -eq $objKey) {
                        continue
                    }
                    $strDisplayName = Get-UninstallRegistryText -Key $objKey -ValueName 'DisplayName'
                    if ([string]::IsNullOrEmpty($strDisplayName)) {
                        continue
                    }
                    [pscustomobject]@{
                        DisplayName          = $strDisplayName
                        DisplayVersion       = Get-UninstallRegistryText -Key $objKey -ValueName 'DisplayVersion'
                        Publisher            = Get-UninstallRegistryText -Key $objKey -ValueName 'Publisher'
                        Scope                = $objRoot.Scope
                        View                 = $objRoot.Label
                        UserSid              = $objRoot.UserSid
                        IsOtherUser          = ($objRoot.Scope -eq 'User' -and $objRoot.UserSid -ne $script:strCurrentSid)
                        KeyName              = $strKeyName
                        KeyPath              = ('{0}\{1}\{2}' -f $strHiveText, $objRoot.SubKeyPath, $strKeyName)
                        Hive                 = $objRoot.Hive
                        RegistryView         = $objRoot.View
                        SubKeyPath           = $objRoot.SubKeyPath
                        UninstallString      = Get-UninstallRegistryText -Key $objKey -ValueName 'UninstallString'
                        QuietUninstallString = Get-UninstallRegistryText -Key $objKey -ValueName 'QuietUninstallString'
                        WindowsInstaller     = Get-UninstallRegistryNumber -Key $objKey -ValueName 'WindowsInstaller'
                        SystemComponent      = Get-UninstallRegistryNumber -Key $objKey -ValueName 'SystemComponent'
                        ParentKeyName        = Get-UninstallRegistryText -Key $objKey -ValueName 'ParentKeyName'
                        ReleaseType          = Get-UninstallRegistryText -Key $objKey -ValueName 'ReleaseType'
                        InstallLocation      = Get-UninstallRegistryText -Key $objKey -ValueName 'InstallLocation'
                        ValueNames           = [string[]]@($objKey.GetValueNames())
                    }
                } catch {
                    # One unreadable key must not stop the search of the others.
                    Write-Debug -Message ('Key {0}\{1}: {2}' -f $objRoot.SubKeyPath, $strKeyName, $_.Exception.Message)
                } finally {
                    if ($null -ne $objKey) {
                        $objKey.Dispose()
                    }
                }
            }
        } catch {
            # A root that cannot be opened (for example a hive that unloads) is skipped.
            Write-Debug -Message ('Root {0}: {1}' -f $objRoot.SubKeyPath, $_.Exception.Message)
        } finally {
            if ($null -ne $objUninstall) {
                $objUninstall.Dispose()
            }
            if ($null -ne $objBase) {
                $objBase.Dispose()
            }
        }
    }
}

function Test-UninstallEntryPresent {
    # .SYNOPSIS
    # Tests whether the registry key of an entry still exists.
    #
    # .DESCRIPTION
    # Opens the key again in the same hive and view.
    #
    # .PARAMETER Entry
    # An entry from Get-UninstallEntry.
    #
    # .EXAMPLE
    # Test-UninstallEntryPresent -Entry $objEntry
    #
    # # $false after a successful uninstall.
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [bool] $true when the key exists.
    #
    # .NOTES
    # PRIVATE/INTERNAL HELPER. Not part of the public API surface. Parameters,
    # return shape, and positional contract may change without notice.
    #
    # Positional parameters: none.
    #
    # Version: 1.0.20261214.0
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([bool])]
    param (
        [Parameter(Mandatory = $true)]
        [pscustomobject]$Entry
    )

    $objBase = $null
    $objKey = $null
    try {
        $objBase = [Microsoft.Win32.RegistryKey]::OpenBaseKey($Entry.Hive, $Entry.RegistryView)
        $objKey = $objBase.OpenSubKey(('{0}\{1}' -f $Entry.SubKeyPath, $Entry.KeyName), $false)
        return ($null -ne $objKey)
    } finally {
        if ($null -ne $objKey) {
            $objKey.Dispose()
        }
        if ($null -ne $objBase) {
            $objBase.Dispose()
        }
    }
}
#endregion Registry

#region Command building
function Split-UninstallCommandLine {
    # .SYNOPSIS
    # Splits a command line into the program path and its arguments.
    #
    # .DESCRIPTION
    # Expands environment variables first. A quoted path ends at the closing
    # quote. An unquoted path ends after .exe, .com, .bat or .cmd followed by
    # a space or the end; when there is more than one such place (a path with
    # spaces), the first one that is an existing file wins. A command that
    # starts with rundll32 maps to rundll32.exe in the system folder. A bare
    # file name (no folder) is looked up in the system folder only. Returns
    # $null when no path is found or the path is relative with a folder.
    #
    # .PARAMETER CommandLine
    # The command line, for example an UninstallString.
    #
    # .EXAMPLE
    # (Split-UninstallCommandLine -CommandLine 'C:\Program Files\App\unins000.exe /SILENT').FilePath
    #
    # # C:\Program Files\App\unins000.exe
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [pscustomobject] Properties FilePath, Arguments, Exists. $null when the
    # command cannot be split.
    #
    # .NOTES
    # PRIVATE/INTERNAL HELPER. Not part of the public API surface. Parameters,
    # return shape, and positional contract may change without notice.
    #
    # Positional parameters: none.
    #
    # Version: 1.0.20261214.0
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([pscustomobject])]
    param (
        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$CommandLine
    )

    $strText = [System.Environment]::ExpandEnvironmentVariables($CommandLine).Trim()
    if ($strText.Length -eq 0) {
        return $null
    }
    $strPath = ''
    $strRest = ''
    $objRunDll = [regex]::Match($strText, '^"?(?:[^"\s]*[\\/])?rundll32(?:\.exe)?"?(?:\s+(?<rest>.*))?$', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
    if ($objRunDll.Success) {
        $strPath = Join-Path -Path ([System.Environment]::SystemDirectory) -ChildPath 'rundll32.exe'
        $strRest = $objRunDll.Groups['rest'].Value.Trim()
    } elseif ($strText.StartsWith('"')) {
        $intEnd = $strText.IndexOf('"', 1)
        if ($intEnd -lt 2) {
            return $null
        }
        $strPath = $strText.Substring(1, $intEnd - 1).Trim()
        $strRest = $strText.Substring($intEnd + 1).Trim()
    } else {
        $objMatches = [regex]::Matches($strText, '\.(?:exe|com|bat|cmd)(?=\s|$)', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
        if ($objMatches.Count -eq 0) {
            return $null
        }
        $strPath = $strText.Substring(0, $objMatches[0].Index + $objMatches[0].Length)
        foreach ($objMatch in $objMatches) {
            $strCandidate = $strText.Substring(0, $objMatch.Index + $objMatch.Length)
            if (Test-Path -LiteralPath $strCandidate -PathType Leaf) {
                $strPath = $strCandidate
                break
            }
        }
        $strRest = $strText.Substring($strPath.Length).Trim()
    }

    $boolFull = $strPath -match '^(?:[A-Za-z]:[\\/]|\\\\[^\\/])'
    $boolBare = $strPath.IndexOfAny([char[]]@('\', '/')) -lt 0
    if (-not ($boolFull -or $boolBare)) {
        return $null
    }
    if ($boolBare) {
        # A bare file name is looked up in the system folder only, never in the working folder.
        $strPath = Join-Path -Path ([System.Environment]::SystemDirectory) -ChildPath $strPath
    }
    return [pscustomobject]@{
        FilePath  = $strPath
        Arguments = $strRest
        Exists    = (Test-Path -LiteralPath $strPath -PathType Leaf)
    }
}

function Get-UninstallProductCode {
    # .SYNOPSIS
    # Returns the Windows Installer product code of an entry, or an empty string.
    #
    # .DESCRIPTION
    # An entry is a Windows Installer product when its key name is a product
    # code and WindowsInstaller is 1 or the UninstallString starts msiexec. An
    # entry whose UninstallString starts msiexec with a product code is also a
    # Windows Installer product, with that code.
    #
    # .PARAMETER Entry
    # An entry from Get-UninstallEntry.
    #
    # .EXAMPLE
    # Get-UninstallProductCode -Entry $objEntry
    #
    # # {23170F69-40C1-2702-2409-000001000000}
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [string] The product code in braces, or an empty string.
    #
    # .NOTES
    # PRIVATE/INTERNAL HELPER. Not part of the public API surface. Parameters,
    # return shape, and positional contract may change without notice.
    #
    # Positional parameters: none.
    #
    # Version: 1.0.20261214.0
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([string])]
    param (
        [Parameter(Mandatory = $true)]
        [pscustomobject]$Entry
    )

    $strMsiexecPattern = '^\s*"?(?:[^"]*[\\/])?msiexec(?:\.exe)?"?(?:\s|$)'
    $boolMsiexec = $Entry.UninstallString -match $strMsiexecPattern
    $boolKeyIsCode = $Entry.KeyName -match ('^' + $script:strProductCodePattern + '$')
    if ($boolKeyIsCode -and ($Entry.WindowsInstaller -eq 1 -or $boolMsiexec)) {
        return $Entry.KeyName.ToUpperInvariant()
    }
    if ($boolMsiexec) {
        $objCode = [regex]::Match($Entry.UninstallString, $script:strProductCodePattern)
        if ($objCode.Success) {
            return $objCode.Value.ToUpperInvariant()
        }
    }
    return ''
}

function Get-UninstallFileMarker {
    # .SYNOPSIS
    # Detects the installer technology of an uninstaller file from marker text.
    #
    # .DESCRIPTION
    # Reads the file (the first and the last 8 MB of a larger file) and looks
    # for these byte strings, in this order: ".wixburn" (the PE section of a
    # WiX Burn bundle), "Inno Setup", "Nullsoft" (NSIS), "InstallShield".
    #
    # .PARAMETER FilePath
    # The full path of the uninstaller.
    #
    # .EXAMPLE
    # Get-UninstallFileMarker -FilePath 'C:\Program Files\App\uninst.exe'
    #
    # # Nsis
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [string] Burn, Inno, Nsis, InstallShield, or an empty string.
    #
    # .NOTES
    # PRIVATE/INTERNAL HELPER. Not part of the public API surface. Parameters,
    # return shape, and positional contract may change without notice.
    #
    # Positional parameters: none.
    #
    # Version: 1.0.20261214.0
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([string])]
    param (
        [Parameter(Mandatory = $true)]
        [string]$FilePath
    )

    $intPart = 8MB
    $objStream = $null
    try {
        $objStream = [System.IO.File]::Open($FilePath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        $listText = New-Object -TypeName 'System.Collections.Generic.List[string]'
        $objLatin1 = [System.Text.Encoding]::GetEncoding(28591)
        $intFirst = [int][System.Math]::Min($objStream.Length, $intPart)
        $arrBuffer = New-Object -TypeName 'byte[]' -ArgumentList $intFirst
        $intRead = $objStream.Read($arrBuffer, 0, $intFirst)
        $listText.Add($objLatin1.GetString($arrBuffer, 0, $intRead))
        if ($objStream.Length -gt (2 * $intPart)) {
            [void]$objStream.Seek(-$intPart, [System.IO.SeekOrigin]::End)
            $arrBuffer = New-Object -TypeName 'byte[]' -ArgumentList $intPart
            $intRead = $objStream.Read($arrBuffer, 0, $intPart)
            $listText.Add($objLatin1.GetString($arrBuffer, 0, $intRead))
        } elseif ($objStream.Length -gt $intPart) {
            $intRest = [int]($objStream.Length - $intPart)
            $arrBuffer = New-Object -TypeName 'byte[]' -ArgumentList $intRest
            $intRead = $objStream.Read($arrBuffer, 0, $intRest)
            $listText.Add($objLatin1.GetString($arrBuffer, 0, $intRead))
        }
        $strText = $listText -join ''
        if ($strText.IndexOf('.wixburn', [System.StringComparison]::Ordinal) -ge 0) {
            return 'Burn'
        }
        if ($strText.IndexOf('Inno Setup', [System.StringComparison]::Ordinal) -ge 0) {
            return 'Inno'
        }
        if ($strText.IndexOf('Nullsoft', [System.StringComparison]::Ordinal) -ge 0) {
            return 'Nsis'
        }
        if ($strText.IndexOf('InstallShield', [System.StringComparison]::Ordinal) -ge 0) {
            return 'InstallShield'
        }
        return ''
    } catch {
        # An unreadable file has no marker; the caller treats it as an unknown EXE.
        Write-Debug -Message ('Marker read {0}: {1}' -f $FilePath, $_.Exception.Message)
        return ''
    } finally {
        if ($null -ne $objStream) {
            $objStream.Dispose()
        }
    }
}

function Get-UninstallExeType {
    # .SYNOPSIS
    # Detects the installer type of an EXE uninstall entry.
    #
    # .DESCRIPTION
    # Uses the registry values first: BundleCachePath, BundleProviderKey or
    # BundleUpgradeCode (WiX Burn), a key name that ends in _is1 or the value
    # "Inno Setup: App Path" (Inno Setup), a path under "InstallShield
    # Installation Information" or the -removeonly switch (InstallShield),
    # Update.exe with --uninstall
    # (Squirrel), rundll32 with dfshim (ClickOnce). Then the marker text of the
    # uninstaller file. Otherwise Exe.
    #
    # .PARAMETER Entry
    # An entry from Get-UninstallEntry.
    #
    # .PARAMETER Command
    # The split command from Split-UninstallCommandLine.
    #
    # .EXAMPLE
    # Get-UninstallExeType -Entry $objEntry -Command $objCommand
    #
    # # Inno
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [string] Burn, Inno, Nsis, InstallShield, Squirrel, ClickOnce or Exe.
    #
    # .NOTES
    # PRIVATE/INTERNAL HELPER. Not part of the public API surface. Parameters,
    # return shape, and positional contract may change without notice.
    #
    # Positional parameters: none.
    #
    # Version: 1.0.20261214.0
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([string])]
    param (
        [Parameter(Mandatory = $true)]
        [pscustomobject]$Entry,

        [Parameter(Mandatory = $true)]
        [pscustomobject]$Command
    )

    $arrValueName = @($Entry.ValueNames)
    $strFileName = [System.IO.Path]::GetFileName($Command.FilePath)
    if ($strFileName -ieq 'rundll32.exe' -and $Command.Arguments -match '(?i)dfshim') {
        return 'ClickOnce'
    }
    foreach ($strBurnValue in @('BundleCachePath', 'BundleProviderKey', 'BundleUpgradeCode')) {
        if ($arrValueName -contains $strBurnValue) {
            return 'Burn'
        }
    }
    if ($Entry.KeyName -match '(?i)_is1$' -or $arrValueName -contains 'Inno Setup: App Path') {
        return 'Inno'
    }
    if ($Command.FilePath -match '(?i)\\InstallShield Installation Information\\' -or $Command.Arguments -match '(?i)(?<!\S)-removeonly(?!\S)') {
        return 'InstallShield'
    }
    if ($strFileName -ieq 'Update.exe' -and $Command.Arguments -match '(?i)--uninstall') {
        return 'Squirrel'
    }
    if ($Command.Exists) {
        $strMarker = Get-UninstallFileMarker -FilePath $Command.FilePath
        if (-not [string]::IsNullOrEmpty($strMarker)) {
            return $strMarker
        }
    }
    return 'Exe'
}

function Add-UninstallSwitch {
    # .SYNOPSIS
    # Adds a switch to an argument string when the string does not have it.
    #
    # .DESCRIPTION
    # Tests the argument string with a pattern. When the pattern does not
    # match, appends the switch with one space.
    #
    # .PARAMETER ArgumentText
    # The current arguments.
    #
    # .PARAMETER Token
    # The switch to add.
    #
    # .PARAMETER PresentPattern
    # A regular expression that matches when the switch, or a switch with the
    # same effect, is already present.
    #
    # .PARAMETER CaseSensitive
    # Matches the pattern with case. NSIS /S needs it.
    #
    # .EXAMPLE
    # Add-UninstallSwitch -ArgumentText '' -Token '/S' -PresentPattern '(?<!\S)/S(?!\S)' -CaseSensitive
    #
    # # /S
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [string] The arguments with the switch.
    #
    # .NOTES
    # PRIVATE/INTERNAL HELPER. Not part of the public API surface. Parameters,
    # return shape, and positional contract may change without notice.
    #
    # Positional parameters: none.
    #
    # Version: 1.0.20261214.0
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([string])]
    param (
        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$ArgumentText,

        [Parameter(Mandatory = $true)]
        [string]$Token,

        [Parameter(Mandatory = $true)]
        [string]$PresentPattern,

        [switch]$CaseSensitive
    )

    $boolPresent = $false
    if ($CaseSensitive) {
        $boolPresent = $ArgumentText -cmatch $PresentPattern
    } else {
        $boolPresent = $ArgumentText -match $PresentPattern
    }
    if ($boolPresent) {
        return $ArgumentText
    }
    return ('{0} {1}' -f $ArgumentText, $Token).Trim()
}

function New-UninstallPlan {
    # .SYNOPSIS
    # Builds the silent uninstall command for one entry.
    #
    # .DESCRIPTION
    # Applies the rules of the script help (MSI, QuietUninstallString,
    # UninstallString with the switches of the detected type, -Arguments,
    # -ArgumentMode, -InstallerType). When no silent command can be built,
    # CanRun is $false and Reason says why.
    #
    # .PARAMETER Entry
    # An entry from Get-UninstallEntry.
    #
    # .EXAMPLE
    # $objPlan = New-UninstallPlan -Entry $objEntry
    #
    # # $objPlan.CommandText is the command to run.
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [pscustomobject] Properties InstallerType, Source, FilePath, Arguments,
    # CommandText, LogPath, CanRun, Reason.
    #
    # .NOTES
    # PRIVATE/INTERNAL HELPER. Not part of the public API surface. Parameters,
    # return shape, and positional contract may change without notice.
    #
    # Positional parameters: none.
    #
    # Version: 1.0.20261214.0
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([pscustomobject])]
    param (
        [Parameter(Mandatory = $true)]
        [pscustomobject]$Entry
    )

    $strStamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $strLogBase = Join-Path -Path $script:strLogFolder -ChildPath ('{0}_{1}_{2}' -f (Get-UninstallSafeFileName -Text $Entry.DisplayName), (Get-UninstallSafeFileName -Text $Entry.DisplayVersion), $strStamp)
    $objPlan = [pscustomobject]@{
        InstallerType = $InstallerType
        Source        = ''
        FilePath      = ''
        Arguments     = ''
        CommandText   = ''
        LogPath       = ''
        CanRun        = $false
        Reason        = ''
    }
    $strExtra = ''
    if (-not [string]::IsNullOrEmpty($Arguments)) {
        $strExtra = $Arguments.Trim()
    }

    #region MSI
    $strProductCode = Get-UninstallProductCode -Entry $Entry
    if ($InstallerType -eq 'Msi' -or ($InstallerType -eq 'Auto' -and -not [string]::IsNullOrEmpty($strProductCode))) {
        $objPlan.InstallerType = 'Msi'
        if ([string]::IsNullOrEmpty($strProductCode)) {
            $objCode = [regex]::Match(('{0} {1}' -f $Entry.KeyName, $Entry.UninstallString), $script:strProductCodePattern)
            if ($objCode.Success) {
                $strProductCode = $objCode.Value.ToUpperInvariant()
            }
        }
        if ([string]::IsNullOrEmpty($strProductCode)) {
            $objPlan.Reason = 'InstallerType Msi is set, but the entry has no product code in its key name or UninstallString.'
            return $objPlan
        }
        if ($Entry.IsOtherUser) {
            $objPlan.Reason = ('The MSI entry belongs to the user {0}. Windows Installer manages a per-user product in the context of its user. Run the script as that user.' -f $Entry.UserSid)
            return $objPlan
        }
        $objPlan.Source = 'ProductCode'
        $objPlan.LogPath = $strLogBase + '.msi.log'
        $objPlan.FilePath = Join-Path -Path ([System.Environment]::SystemDirectory) -ChildPath 'msiexec.exe'
        $strSwitches = '/qn /norestart REBOOT=ReallySuppress /l*v "{0}"' -f $objPlan.LogPath
        if ($strExtra.Length -gt 0 -and $ArgumentMode -eq 'Replace') {
            $strSwitches = $strExtra
            $objPlan.LogPath = ''
        } elseif ($strExtra.Length -gt 0) {
            $strSwitches = '{0} {1}' -f $strSwitches, $strExtra
        }
        $objPlan.Arguments = '/x {0} {1}' -f $strProductCode, $strSwitches
        $objPlan.CommandText = 'msiexec.exe {0}' -f $objPlan.Arguments
        $objPlan.CanRun = $true
        return $objPlan
    }
    #endregion MSI

    #region Source string
    # Only SYSTEM sees another user's entry. That user writes its command line,
    # so the script does not read, test or run it.
    if ($Entry.IsOtherUser) {
        $objPlan.InstallerType = 'Exe'
        $objPlan.Reason = ('The entry belongs to the user {0}. Its uninstall command comes from that user and does not run as {1}. Run the script as that user.' -f $Entry.UserSid, $script:strCurrentSid)
        return $objPlan
    }
    $strSource = ''
    $strSourceName = ''
    if ($InstallerType -eq 'Auto' -and -not [string]::IsNullOrEmpty($Entry.QuietUninstallString)) {
        $strSource = $Entry.QuietUninstallString
        $strSourceName = 'QuietUninstallString'
    } elseif (-not [string]::IsNullOrEmpty($Entry.UninstallString)) {
        $strSource = $Entry.UninstallString
        $strSourceName = 'UninstallString'
    } elseif (-not [string]::IsNullOrEmpty($Entry.QuietUninstallString)) {
        $strSource = $Entry.QuietUninstallString
        $strSourceName = 'QuietUninstallString'
    }
    if ([string]::IsNullOrEmpty($strSource)) {
        $objPlan.InstallerType = 'Exe'
        $objPlan.Reason = 'The entry has no UninstallString and no QuietUninstallString.'
        return $objPlan
    }
    $objPlan.Source = $strSourceName
    $objCommand = Split-UninstallCommandLine -CommandLine $strSource
    if ($null -eq $objCommand) {
        $objPlan.InstallerType = 'Exe'
        $objPlan.Reason = ('The {0} has no program path that ends in .exe, .com, .bat or .cmd, or the path is relative: {1}' -f $strSourceName, $strSource)
        return $objPlan
    }

    $strType = $InstallerType
    if ($strType -eq 'Auto') {
        $strType = Get-UninstallExeType -Entry $Entry -Command $objCommand
    }
    if ($strType -eq 'InstallShield' -and [System.IO.Path]::GetFileName($objCommand.FilePath) -ieq 'rundll32.exe') {
        # Old InstallShield entries start setup.exe through rundll32 Ctor.dll,LaunchSetup.
        $objInner = [regex]::Match($objCommand.Arguments, '(?i)LaunchSetup\s*(?<inner>.+)$')
        if ($objInner.Success) {
            $objInnerCommand = Split-UninstallCommandLine -CommandLine $objInner.Groups['inner'].Value
            if ($null -ne $objInnerCommand) {
                $objCommand = $objInnerCommand
            }
        }
    }
    if ($strType -eq 'Exe' -and $InstallerType -eq 'Auto' -and $strSourceName -eq 'UninstallString' -and [System.IO.Path]::GetFileName($objCommand.FilePath) -ieq 'rundll32.exe' -and $objCommand.Arguments -match '(?i)LaunchSetup') {
        $strType = 'InstallShield'
        $objInner = [regex]::Match($objCommand.Arguments, '(?i)LaunchSetup\s*(?<inner>.+)$')
        if ($objInner.Success) {
            $objInnerCommand = Split-UninstallCommandLine -CommandLine $objInner.Groups['inner'].Value
            if ($null -ne $objInnerCommand) {
                $objCommand = $objInnerCommand
            }
        }
    }
    $objPlan.InstallerType = $strType
    if ($strSourceName -eq 'QuietUninstallString' -and $InstallerType -eq 'Auto') {
        # The vendor's quiet command runs as written; the detected type is only reported.
        $objPlan.InstallerType = ('{0} (quiet string)' -f $strType)
    }
    if ($strType -eq 'ClickOnce') {
        $objPlan.Reason = 'The entry is a ClickOnce application. ClickOnce has no silent uninstall command.'
        return $objPlan
    }
    if (-not $objCommand.Exists) {
        $objPlan.Reason = ('The uninstaller {0} is not on the device. The entry may be orphaned: see Windows\Registry\Remove-AppRegistryEntries.ps1.' -f $objCommand.FilePath)
        return $objPlan
    }
    #endregion Source string

    #region Switches
    $strArguments = $objCommand.Arguments
    if ($strSourceName -eq 'UninstallString' -or $InstallerType -ne 'Auto') {
        switch ($strType) {
            'Inno' {
                $objPlan.LogPath = $strLogBase + '.inno.log'
                $strArguments = Add-UninstallSwitch -ArgumentText $strArguments -Token '/VERYSILENT' -PresentPattern '(?i)(?<!\S)/VERYSILENT(?!\S)'
                $strArguments = Add-UninstallSwitch -ArgumentText $strArguments -Token '/SUPPRESSMSGBOXES' -PresentPattern '(?i)(?<!\S)/SUPPRESSMSGBOXES(?!\S)'
                $strArguments = Add-UninstallSwitch -ArgumentText $strArguments -Token '/NORESTART' -PresentPattern '(?i)(?<!\S)/NORESTART(?!\S)'
                $strArguments = Add-UninstallSwitch -ArgumentText $strArguments -Token ('/LOG="{0}"' -f $objPlan.LogPath) -PresentPattern '(?i)(?<!\S)/LOG(?:=|\s|$)'
            }
            'Nsis' {
                $strArguments = Add-UninstallSwitch -ArgumentText $strArguments -Token '/S' -PresentPattern '(?<!\S)/S(?!\S)' -CaseSensitive
            }
            'Burn' {
                $objPlan.LogPath = $strLogBase + '.burn.log'
                $strArguments = Add-UninstallSwitch -ArgumentText $strArguments -Token '/uninstall' -PresentPattern '(?i)(?<!\S)[-/]uninstall(?!\S)'
                $strArguments = Add-UninstallSwitch -ArgumentText $strArguments -Token '/quiet' -PresentPattern '(?i)(?<!\S)[-/](?:quiet|q|silent|passive)(?!\S)'
                $strArguments = Add-UninstallSwitch -ArgumentText $strArguments -Token '/norestart' -PresentPattern '(?i)(?<!\S)[-/]norestart(?!\S)'
                $strArguments = Add-UninstallSwitch -ArgumentText $strArguments -Token ('/log "{0}"' -f $objPlan.LogPath) -PresentPattern '(?i)(?<!\S)[-/](?:log|l)(?!\S)'
            }
            'InstallShield' {
                $objPlan.LogPath = $strLogBase + '.installshield.log'
                $strArguments = Add-UninstallSwitch -ArgumentText $strArguments -Token '-s' -PresentPattern '(?i)(?<!\S)[-/]s(?!\S)'
                $strArguments = Add-UninstallSwitch -ArgumentText $strArguments -Token ('-f2"{0}"' -f $objPlan.LogPath) -PresentPattern '(?i)(?<!\S)[-/]f2'
            }
            'Squirrel' {
                $strArguments = Add-UninstallSwitch -ArgumentText $strArguments -Token '--uninstall' -PresentPattern '(?i)(?<!\S)--uninstall(?!\S)'
                $strArguments = Add-UninstallSwitch -ArgumentText $strArguments -Token '-s' -PresentPattern '(?i)(?<!\S)(?:-s|--silent)(?!\S)'
            }
            default {
                if ($strExtra.Length -eq 0) {
                    $objPlan.Reason = ('The {0} is an EXE of unknown type with no QuietUninstallString. The script does not guess silent switches. Give them with -Arguments.' -f $strSourceName)
                    $objPlan.FilePath = $objCommand.FilePath
                    $objPlan.CommandText = $strSource
                    return $objPlan
                }
            }
        }
    }
    if ($strExtra.Length -gt 0) {
        if ($ArgumentMode -eq 'Replace') {
            $strArguments = $strExtra
            $objPlan.LogPath = ''
        } else {
            $strArguments = ('{0} {1}' -f $strArguments, $strExtra).Trim()
        }
    }
    #endregion Switches

    $strExtension = [System.IO.Path]::GetExtension($objCommand.FilePath)
    if ($strExtension -ieq '.bat' -or $strExtension -ieq '.cmd') {
        $objPlan.FilePath = $env:ComSpec
        $objPlan.Arguments = ('/d /c ""{0}" {1}"' -f $objCommand.FilePath, $strArguments)
    } else {
        $objPlan.FilePath = $objCommand.FilePath
        $objPlan.Arguments = $strArguments
    }
    $objPlan.CommandText = ('"{0}" {1}' -f $objCommand.FilePath, $strArguments).Trim()
    $objPlan.CanRun = $true
    return $objPlan
}
#endregion Command building

#region Run
function Wait-UninstallProcessTree {
    # .SYNOPSIS
    # Waits for a process and every process that it starts, up to a deadline.
    #
    # .DESCRIPTION
    # Polls Win32_Process every 2 seconds. A process joins the tree when its
    # parent is in the tree and it started after the parent. A tracked process
    # counts as running while a process with the same id and start time
    # exists, so a reused process id does not extend the wait. When the
    # process list cannot be read, the function waits for the first process
    # only.
    #
    # .PARAMETER Process
    # The process that Start-Process returned.
    #
    # .PARAMETER Deadline
    # The time at which the wait stops.
    #
    # .EXAMPLE
    # $boolDone = Wait-UninstallProcessTree -Process $objProcess -Deadline (Get-Date).AddMinutes(30)
    #
    # # $true when the whole tree ended before the deadline.
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [bool] $true when every process of the tree ended, $false at the deadline.
    #
    # .NOTES
    # PRIVATE/INTERNAL HELPER. Not part of the public API surface. Parameters,
    # return shape, and positional contract may change without notice.
    #
    # Positional parameters: none.
    #
    # Version: 1.0.20261214.0
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([bool])]
    param (
        [Parameter(Mandatory = $true)]
        [System.Diagnostics.Process]$Process,

        [Parameter(Mandatory = $true)]
        [datetime]$Deadline
    )

    $hashtableTracked = @{}
    $hashtableTracked[[int]$Process.Id] = $Process.StartTime
    $boolCimWorks = $true
    while ($true) {
        if (-not $boolCimWorks) {
            $intLeft = [int][System.Math]::Max(0, ($Deadline - (Get-Date)).TotalMilliseconds)
            return $Process.WaitForExit($intLeft)
        }
        $arrProcess = @()
        # Read the exit state before the snapshot. A process that exits after
        # this read is still counted as running, so the next snapshot shows any
        # child that it started just before the exit.
        $boolExited = $Process.HasExited
        try {
            $arrProcess = @(Get-CimInstance -ClassName Win32_Process -Property ProcessId, ParentProcessId, CreationDate -ErrorAction Stop)
        } catch {
            # Without the process list only the first process can be waited for.
            Write-UninstallLog -Level Warning -Message ('The process list cannot be read ({0}). The script waits for the first process only.' -f $_.Exception.Message)
            $boolCimWorks = $false
            continue
        }
        $boolRunning = -not $boolExited
        $boolAdded = $true
        while ($boolAdded) {
            $boolAdded = $false
            foreach ($objItem in $arrProcess) {
                $intId = [int]$objItem.ProcessId
                $intParent = [int]$objItem.ParentProcessId
                if ($hashtableTracked.ContainsKey($intId) -or -not $hashtableTracked.ContainsKey($intParent)) {
                    continue
                }
                if ($null -ne $objItem.CreationDate -and $objItem.CreationDate -ge $hashtableTracked[$intParent].AddSeconds(-1)) {
                    $hashtableTracked[$intId] = $objItem.CreationDate
                    $boolAdded = $true
                    Write-Debug -Message ('Tracking child process {0} of {1}.' -f $intId, $intParent)
                }
            }
        }
        if (-not $boolRunning) {
            foreach ($objItem in $arrProcess) {
                $intId = [int]$objItem.ProcessId
                if ($intId -eq $Process.Id -or -not $hashtableTracked.ContainsKey($intId) -or $null -eq $objItem.CreationDate) {
                    continue
                }
                if ([System.Math]::Abs(($objItem.CreationDate - $hashtableTracked[$intId]).TotalSeconds) -lt 2) {
                    $boolRunning = $true
                    break
                }
            }
        }
        if (-not $boolRunning) {
            return $true
        }
        if ((Get-Date) -ge $Deadline) {
            return $false
        }
        Start-Sleep -Seconds 2
    }
}

function Invoke-UninstallPlan {
    # .SYNOPSIS
    # Runs the command of a plan and returns the exit code.
    #
    # .DESCRIPTION
    # Starts the uninstaller hidden, in the temporary folder, and waits for
    # its process tree up to -TimeoutMinutes of the script. Returns $null at
    # the timeout.
    #
    # .PARAMETER Plan
    # A plan from New-UninstallPlan with CanRun = $true.
    #
    # .EXAMPLE
    # $intExitCode = Invoke-UninstallPlan -Plan $objPlan
    #
    # # 0 after a successful uninstall.
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [object] The exit code as [int], or $null when the wait timed out.
    #
    # .NOTES
    # PRIVATE/INTERNAL HELPER. Not part of the public API surface. Parameters,
    # return shape, and positional contract may change without notice.
    #
    # Positional parameters: none.
    #
    # Version: 1.0.20261214.0
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([object])]
    param (
        [Parameter(Mandatory = $true)]
        [pscustomobject]$Plan
    )

    $hashtableStart = @{
        FilePath         = $Plan.FilePath
        PassThru         = $true
        WindowStyle      = 'Hidden'
        WorkingDirectory = [System.IO.Path]::GetTempPath()
        ErrorAction      = 'Stop'
    }
    if (-not [string]::IsNullOrEmpty($Plan.Arguments)) {
        $hashtableStart['ArgumentList'] = $Plan.Arguments
    }
    $objProcess = Start-Process @hashtableStart
    # Reading the handle keeps the exit code readable after the process ends.
    $null = $objProcess.Handle
    $boolDone = Wait-UninstallProcessTree -Process $objProcess -Deadline ((Get-Date).AddMinutes($TimeoutMinutes))
    if (-not $boolDone) {
        return $null
    }
    [void]$objProcess.WaitForExit(5000)
    return [int]$objProcess.ExitCode
}

function Get-UninstallOutcome {
    # .SYNOPSIS
    # Maps the exit code and the entry check to a result and an exit code.
    #
    # .DESCRIPTION
    # 0 with the entry gone is Removed. 0 with the entry present is
    # StillPresent (9003). 3010 and 1641 pass through. MSI 1605 with the entry
    # gone is AlreadyRemoved (0), with the entry present StaleEntry (1605).
    # Any other code passes through as Failed.
    #
    # .PARAMETER ExitCode
    # The exit code of the uninstaller.
    #
    # .PARAMETER Present
    # $true when the entry is still in the registry.
    #
    # .PARAMETER Msi
    # $true for a Windows Installer entry.
    #
    # .EXAMPLE
    # Get-UninstallOutcome -ExitCode 3010 -Present $false -Msi $true
    #
    # # Result RemovedRestartRequired, ExitCode 3010.
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [pscustomobject] Properties Result, ExitCode, Failed.
    #
    # .NOTES
    # PRIVATE/INTERNAL HELPER. Not part of the public API surface. Parameters,
    # return shape, and positional contract may change without notice.
    #
    # Positional parameters: none.
    #
    # Version: 1.0.20261214.0
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([pscustomobject])]
    param (
        [Parameter(Mandatory = $true)]
        [int]$ExitCode,

        [Parameter(Mandatory = $true)]
        [bool]$Present,

        [Parameter(Mandatory = $true)]
        [bool]$Msi
    )

    if ($ExitCode -eq 0 -and -not $Present) {
        return [pscustomobject]@{ Result = 'Removed'; ExitCode = 0; Failed = $false }
    }
    if ($ExitCode -eq 0) {
        return [pscustomobject]@{ Result = 'StillPresent'; ExitCode = $script:intExitStillPresent; Failed = $true }
    }
    if ($ExitCode -eq 3010 -or $ExitCode -eq 1641) {
        $strResult = 'RemovedRestartRequired'
        if ($Present) {
            $strResult = 'RestartRequired'
        }
        return [pscustomobject]@{ Result = $strResult; ExitCode = $ExitCode; Failed = $false }
    }
    if ($ExitCode -eq 1605 -and $Msi -and -not $Present) {
        return [pscustomobject]@{ Result = 'AlreadyRemoved'; ExitCode = 0; Failed = $false }
    }
    if ($ExitCode -eq 1605 -and $Msi) {
        return [pscustomobject]@{ Result = 'StaleEntry'; ExitCode = 1605; Failed = $true }
    }
    return [pscustomobject]@{ Result = 'Failed'; ExitCode = $ExitCode; Failed = $true }
}

function Wait-UninstallEntryGone {
    # .SYNOPSIS
    # Waits up to 30 seconds for the registry key of an entry to go away.
    #
    # .DESCRIPTION
    # Some uninstallers remove the key just after their process ends. Checks
    # every 2 seconds.
    #
    # .PARAMETER Entry
    # An entry from Get-UninstallEntry.
    #
    # .EXAMPLE
    # $boolPresent = Wait-UninstallEntryGone -Entry $objEntry
    #
    # # $false when the key is gone.
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [bool] $true when the key is still present after the wait.
    #
    # .NOTES
    # PRIVATE/INTERNAL HELPER. Not part of the public API surface. Parameters,
    # return shape, and positional contract may change without notice.
    #
    # Positional parameters: none.
    #
    # Version: 1.0.20261214.0
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([bool])]
    param (
        [Parameter(Mandatory = $true)]
        [pscustomobject]$Entry
    )

    $dateDeadline = (Get-Date).AddSeconds(30)
    while ($true) {
        if (-not (Test-UninstallEntryPresent -Entry $Entry)) {
            return $false
        }
        if ((Get-Date) -ge $dateDeadline) {
            return $true
        }
        Start-Sleep -Seconds 2
    }
}

function New-UninstallResult {
    # .SYNOPSIS
    # Makes the output object for one entry.
    #
    # .DESCRIPTION
    # Combines the entry, the plan and the outcome.
    #
    # .PARAMETER Entry
    # An entry from Get-UninstallEntry.
    #
    # .PARAMETER Plan
    # The plan from New-UninstallPlan.
    #
    # .PARAMETER ExitCode
    # The exit code for the entry, or $null.
    #
    # .PARAMETER Result
    # The result text.
    #
    # .PARAMETER Removed
    # $true when the entry is gone.
    #
    # .EXAMPLE
    # New-UninstallResult -Entry $objEntry -Plan $objPlan -ExitCode 0 -Result 'Removed' -Removed $true
    #
    # # One output object.
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [pscustomobject] The output object of the script.
    #
    # .NOTES
    # PRIVATE/INTERNAL HELPER. Not part of the public API surface. Parameters,
    # return shape, and positional contract may change without notice.
    #
    # Positional parameters: none.
    #
    # Version: 1.0.20261214.0
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([pscustomobject])]
    param (
        [Parameter(Mandatory = $true)]
        [pscustomobject]$Entry,

        [Parameter(Mandatory = $true)]
        [pscustomobject]$Plan,

        [AllowNull()]
        [object]$ExitCode,

        [Parameter(Mandatory = $true)]
        [string]$Result,

        [bool]$Removed = $false
    )

    return [pscustomobject]@{
        DisplayName    = $Entry.DisplayName
        DisplayVersion = $Entry.DisplayVersion
        Publisher      = $Entry.Publisher
        Scope          = $Entry.Scope
        View           = $Entry.View
        KeyPath        = $Entry.KeyPath
        InstallerType  = $Plan.InstallerType
        Command        = $Plan.CommandText
        ExitCode       = $ExitCode
        Result         = $Result
        Removed        = $Removed
    }
}
#endregion Run

#region Main
$intFinalExitCode = 0
try {
    $script:boolAdministrator = Test-UninstallAdministrator
    $script:strCurrentSid = Get-UninstallCurrentSid
    $script:boolSystem = ($script:strCurrentSid -eq 'S-1-5-18')

    if ([string]::IsNullOrEmpty($LogFolder)) {
        if ($script:boolAdministrator) {
            $LogFolder = Join-Path -Path $env:windir -ChildPath 'Logs\Uninstall-Application'
        } else {
            $LogFolder = Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath 'Uninstall-Application'
        }
    }
    $script:strLogFolder = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($LogFolder)
    [void][System.IO.Directory]::CreateDirectory($script:strLogFolder)
    $script:strLogFile = Join-Path -Path $script:strLogFolder -ChildPath 'Uninstall-Application.log'

    $script:versionMinimum = $null
    $script:versionMaximum = $null
    if (-not [string]::IsNullOrEmpty($MinimumVersion)) {
        $script:versionMinimum = ConvertTo-UninstallVersion -Text $MinimumVersion
        if ($null -eq $script:versionMinimum) {
            throw ('-MinimumVersion "{0}" is not a version number.' -f $MinimumVersion)
        }
    }
    if (-not [string]::IsNullOrEmpty($MaximumVersion)) {
        $script:versionMaximum = ConvertTo-UninstallVersion -Text $MaximumVersion
        if ($null -eq $script:versionMaximum) {
            throw ('-MaximumVersion "{0}" is not a version number.' -f $MaximumVersion)
        }
    }

    $listCriteria = New-Object -TypeName 'System.Collections.Generic.List[string]'
    $listCriteria.Add(('Name "{0}"' -f $Name))
    if ($ExactName) { $listCriteria.Add('ExactName') }
    if (-not [string]::IsNullOrEmpty($Version)) { $listCriteria.Add(('Version "{0}"' -f $Version)) }
    if (-not [string]::IsNullOrEmpty($MinimumVersion)) { $listCriteria.Add(('MinimumVersion {0}' -f $MinimumVersion)) }
    if (-not [string]::IsNullOrEmpty($MaximumVersion)) { $listCriteria.Add(('MaximumVersion {0}' -f $MaximumVersion)) }
    if (-not [string]::IsNullOrEmpty($Publisher)) { $listCriteria.Add(('Publisher "{0}"' -f $Publisher)) }
    Write-UninstallLog -Message ('Start. {0}. Scope {1}. Account {2}, administrator {3}. Log folder {4}.' -f ($listCriteria -join ', '), $Scope, $script:strCurrentSid, $script:boolAdministrator, $script:strLogFolder)

    $listMatch = New-Object -TypeName 'System.Collections.Generic.List[System.Management.Automation.PSObject]'
    foreach ($objEntry in @(Get-UninstallEntry)) {
        if (-not (Test-UninstallEntryMatch -Entry $objEntry)) {
            continue
        }
        if (-not $IncludeSystemComponent -and (Test-UninstallEntryHidden -Entry $objEntry)) {
            Write-UninstallLog -Message ('Skipped (part of another product; use -IncludeSystemComponent): {0} {1} [{2}]' -f $objEntry.DisplayName, $objEntry.DisplayVersion, $objEntry.KeyPath)
            continue
        }
        $listMatch.Add($objEntry)
    }

    if ($listMatch.Count -eq 0) {
        if ($FailIfNotFound) {
            Write-UninstallLog -Level Warning -Message 'No entry matches. Exit code 1605.'
            $intFinalExitCode = 1605
        } else {
            Write-UninstallLog -Message 'No entry matches. Nothing to uninstall.'
        }
        exit $intFinalExitCode
    }

    $listPlanned = New-Object -TypeName 'System.Collections.Generic.List[System.Management.Automation.PSObject]'
    foreach ($objEntry in $listMatch) {
        $objPlan = New-UninstallPlan -Entry $objEntry
        $listPlanned.Add([pscustomobject]@{ Entry = $objEntry; Plan = $objPlan })
        $strPlanText = $objPlan.CommandText
        if (-not $objPlan.CanRun) {
            $strPlanText = 'no command: ' + $objPlan.Reason
        }
        Write-UninstallLog -Message ('Match: {0} {1} | {2} | {3} {4} | {5} | {6}' -f $objEntry.DisplayName, $objEntry.DisplayVersion, $objEntry.Publisher, $objEntry.Scope, $objEntry.View, $objEntry.KeyPath, $strPlanText)
    }

    if ($ListOnly) {
        foreach ($objPlanned in $listPlanned) {
            New-UninstallResult -Entry $objPlanned.Entry -Plan $objPlanned.Plan -ExitCode $null -Result 'Listed' -Removed $false
        }
        Write-UninstallLog -Message ('ListOnly: {0} entries. Nothing ran.' -f $listPlanned.Count)
        exit 0
    }

    if ($listPlanned.Count -gt 1 -and -not $All) {
        Write-UninstallLog -Level Warning -Message ('{0} entries match. Nothing ran. Narrow the filters or use -All. Exit code {1}.' -f $listPlanned.Count, $script:intExitAmbiguous)
        foreach ($objPlanned in $listPlanned) {
            New-UninstallResult -Entry $objPlanned.Entry -Plan $objPlanned.Plan -ExitCode $null -Result 'NotRunAmbiguous' -Removed $false
        }
        exit $script:intExitAmbiguous
    }

    if (-not $script:boolAdministrator -and -not $WhatIfPreference) {
        foreach ($objPlanned in $listPlanned) {
            if ($objPlanned.Entry.Scope -eq 'Machine' -or $objPlanned.Entry.IsOtherUser) {
                Write-UninstallLog -Level Error -Message ('{0} is a machine entry or another user''s entry. Run the script as an administrator. Exit code 740.' -f $objPlanned.Entry.DisplayName)
                exit 740
            }
        }
    }

    $boolFailed = $false
    $boolRestart1641 = $false
    $boolRestart3010 = $false
    foreach ($objPlanned in $listPlanned) {
        $objEntry = $objPlanned.Entry
        $objPlan = $objPlanned.Plan
        $strLabel = '{0} {1} [{2}]' -f $objEntry.DisplayName, $objEntry.DisplayVersion, $objEntry.KeyPath

        if (-not $objPlan.CanRun) {
            Write-UninstallLog -Level Error -Message ('{0}: {1} Exit code {2}.' -f $strLabel, $objPlan.Reason, $script:intExitNoCommand)
            New-UninstallResult -Entry $objEntry -Plan $objPlan -ExitCode $script:intExitNoCommand -Result 'NoSilentCommand' -Removed $false
            if (-not $boolFailed) {
                $boolFailed = $true
                $intFinalExitCode = $script:intExitNoCommand
            }
            continue
        }

        if (-not $PSCmdlet.ShouldProcess($strLabel, ('Run: {0}' -f $objPlan.CommandText))) {
            Write-UninstallLog -Message ('Not run (WhatIf or Confirm): {0}: {1}' -f $strLabel, $objPlan.CommandText)
            New-UninstallResult -Entry $objEntry -Plan $objPlan -ExitCode $null -Result 'Skipped' -Removed $false
            continue
        }

        Write-UninstallLog -Message ('Running for {0}: {1}' -f $strLabel, $objPlan.CommandText)
        $objExitCode = $null
        try {
            $objExitCode = Invoke-UninstallPlan -Plan $objPlan
        } catch {
            Write-UninstallLog -Level Error -Message ('{0}: the uninstaller did not start: {1}' -f $strLabel, $_.Exception.Message)
            New-UninstallResult -Entry $objEntry -Plan $objPlan -ExitCode 1603 -Result 'NotStarted' -Removed $false
            if (-not $boolFailed) {
                $boolFailed = $true
                $intFinalExitCode = 1603
            }
            continue
        }

        if ($null -eq $objExitCode) {
            Write-UninstallLog -Level Error -Message ('{0}: the uninstaller still runs after {1} minutes. The script stops waiting and leaves it running. Exit code 1460.' -f $strLabel, $TimeoutMinutes)
            New-UninstallResult -Entry $objEntry -Plan $objPlan -ExitCode 1460 -Result 'Timeout' -Removed $false
            if (-not $boolFailed) {
                $boolFailed = $true
                $intFinalExitCode = 1460
            }
            continue
        }

        $intExitCode = [int]$objExitCode
        $boolPresent = Test-UninstallEntryPresent -Entry $objEntry
        if ($boolPresent -and ($intExitCode -eq 0 -or $intExitCode -eq 3010 -or $intExitCode -eq 1641)) {
            $boolPresent = Wait-UninstallEntryGone -Entry $objEntry
        }
        $objOutcome = Get-UninstallOutcome -ExitCode $intExitCode -Present $boolPresent -Msi ($objPlan.InstallerType -eq 'Msi')
        $strLogText = ''
        if (-not [string]::IsNullOrEmpty($objPlan.LogPath)) {
            $strLogText = (' Installer log: {0}' -f $objPlan.LogPath)
        }
        $strLevel = 'Info'
        if ($objOutcome.Failed) {
            $strLevel = 'Error'
        }
        Write-UninstallLog -Level $strLevel -Message ('{0}: installer exit code {1}, entry present {2}, result {3}, exit code {4}.{5}' -f $strLabel, $intExitCode, $boolPresent, $objOutcome.Result, $objOutcome.ExitCode, $strLogText)
        if ($objOutcome.Result -eq 'StaleEntry') {
            Write-UninstallLog -Level Warning -Message ('{0}: Windows Installer does not know the product, but the entry is still present. See Windows\Registry\Remove-AppRegistryEntries.ps1.' -f $strLabel)
        }
        New-UninstallResult -Entry $objEntry -Plan $objPlan -ExitCode $objOutcome.ExitCode -Result $objOutcome.Result -Removed (-not $boolPresent)
        if ($objOutcome.Failed) {
            if (-not $boolFailed) {
                $boolFailed = $true
                $intFinalExitCode = $objOutcome.ExitCode
            }
        } elseif ($objOutcome.ExitCode -eq 1641) {
            $boolRestart1641 = $true
        } elseif ($objOutcome.ExitCode -eq 3010) {
            $boolRestart3010 = $true
        }
    }

    if (-not $boolFailed) {
        if ($boolRestart1641) {
            $intFinalExitCode = 1641
        } elseif ($boolRestart3010) {
            $intFinalExitCode = 3010
        } else {
            $intFinalExitCode = 0
        }
    }
    Write-UninstallLog -Message ('End. Exit code {0}.' -f $intFinalExitCode)
} catch {
    Write-UninstallLog -Level Error -Message ('Script error: {0} Exit code 1603.' -f $_.Exception.Message)
    Write-Debug -Message $_.ScriptStackTrace
    $intFinalExitCode = 1603
}
exit $intFinalExitCode
#endregion Main
