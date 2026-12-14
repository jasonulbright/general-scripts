# .SYNOPSIS
# Captures a known-good Windows Installer application into a repair kit, and
# repairs or removes a broken copy of that application with the kit.
#
# .DESCRIPTION
# Capture mode (the default) runs on a computer where the application works.
# You select one or more per-machine entries of Add or Remove Programs. The
# script finds every Windows Installer product of the selection:
#
#   - a plain MSI entry gives one product;
#   - a WiX Burn bundle (for example the Visual C++ runtimes) gives the bundle
#     entry and each MSI package that the bundle registers as a dependent;
#   - a setup program entry (for example a suite with many component MSIs)
#     gives the entry and the MSI products that you select from the same
#     publisher.
#
# For each product the script finds a full source package. It searches the
# Burn package cache (also a cache folder that WiX Burn policy sets), the
# vendor cache folders and the folders that you give,
# and the product source list, in that order. It never uses the cached copy in
# the Windows Installer folder, because embedded cabinets are removed from
# that copy. If one product or patch has no usable source, the script names it
# and writes no kit.
#
# The script then writes the folder <Name>_<Version>_repair with:
#
#   - manifest.json: the products, patches, sources, file hashes;
#   - registry.json: every Windows Installer registry key and value of the
#     products (Uninstall, Installer\Products, Features, UpgradeCodes,
#     Dependencies, Patches, UserData\S-1-5-18 Products and Patches, and the
#     values of each component key that belong to a product);
#   - source\, patches\, bundle\: the full packages, and next to each MSI
#     package the transform files that the product lists;
#   - installer\: the cached transforms and icons of each product from
#     %windir%\Installer\{ProductCode};
#   - Repair-Install.ps1 and Repair-Remove.ps1: the two repair scripts;
#   - a copy of this script, which the two repair scripts call.
#
# Repair mode runs on the broken computer, normally through Repair-Install.ps1
# or Repair-Remove.ps1. It checks the file hashes, the product versions and
# the patch level against the manifest and stops when one is different. It
# saves the current registry data of the products, writes the known-good
# registry data, puts back missing package cache files and cached transforms,
# adds the kit folders to the source lists through the Windows Installer
# automation interface and makes each one the last used source, and runs
# msiexec /fvomus for each product with a verbose log. A product whose source
# list change fails is not repaired and the step reports Failed. The Remove
# action then uninstalls the application: through the bundle or the setup
# program when the kit has one, then msiexec /x for each product that is still
# installed.
#
# Component key paths contain install folders. When the install folder of a
# product on the broken computer is not the captured folder, repair changes
# the captured paths to the local folder. A component value that already
# exists on the broken computer with a different path is not changed.
#
# Restore mode writes a registry backup that repair mode made back to the
# registry.
#
# .PARAMETER ArpKeyName
# Capture mode. The Uninstall key names (product codes or bundle ids) to
# capture, with no selection window. A setup program entry captures only the
# entry; give the product codes of its MSI products as well.
#
# .PARAMETER OutputPath
# Capture mode. The folder that gets the kit folder. The default is the
# folder of this script.
#
# .PARAMETER AdditionalSourcePath
# Capture mode. More folders to search for full MSI and MSP packages, for
# example a folder that a vendor setup program wrote with its layout or admin
# install option. These folders are searched after the package cache and
# before the source list.
#
# .PARAMETER IncludeSystemComponent
# Capture mode. Also show the entries that Add or Remove Programs hides
# (SystemComponent = 1).
#
# .PARAMETER NoGridView
# Capture mode. Use a numbered list in the console in place of Out-GridView.
#
# .PARAMETER Repair
# Selects repair mode.
#
# .PARAMETER KitPath
# Repair mode. The kit folder. The default is the folder of this script.
#
# .PARAMETER Action
# Repair mode. Install repairs the application and keeps it installed.
# Remove repairs the application and then uninstalls it.
#
# .PARAMETER AllowMissingRegistration
# Repair mode. Continue when no registry data of the products exists on this
# computer. Without this switch the script stops, because the application may
# not be installed.
#
# .PARAMETER RestoreBackupPath
# Restore mode. The registry-backup.json file that repair mode wrote.
#
# .EXAMPLE
# .\Invoke-MsiRepairKit.ps1
# # Shows the per-machine Add or Remove Programs entries. Select one or more
# # entries. The kit folder is written next to the script.
#
# .EXAMPLE
# .\Invoke-MsiRepairKit.ps1 -ArpKeyName '{6ba9fb5e-8366-4cc4-bf65-25fe9819b2fc}' -OutputPath 'D:\Kits'
# # Captures one bundle and its MSI packages with no selection window.
#
# .EXAMPLE
# .\Invoke-MsiRepairKit.ps1 -AdditionalSourcePath 'D:\Layouts\VendorSuite'
# # Also searches a vendor layout folder for the full MSI packages.
#
# .EXAMPLE
# D:\Kits\Contoso-App_5.2.0_repair\Repair-Install.ps1
# # Repairs the application on a broken computer and keeps it installed.
#
# .EXAMPLE
# D:\Kits\Contoso-App_5.2.0_repair\Repair-Remove.ps1 -WhatIf
# # Shows the steps of a repair and uninstall and changes nothing.
#
# .EXAMPLE
# .\Invoke-MsiRepairKit.ps1 -RestoreBackupPath 'C:\ProgramData\MsiRepairKit\Contoso-App_5.2.0_repair\20261213-210000\registry-backup.json'
# # Writes a registry backup back to the registry.
#
# .INPUTS
# None. You cannot pipe objects to this script.
#
# .OUTPUTS
# [System.String] Capture mode returns the full path of the kit folder.
# [System.Management.Automation.PSCustomObject] Repair mode returns one object
# for each msiexec or uninstall step, with the properties Step, Code, Name,
# ExitCode, Result and LogPath. The script exit code is 0 for success, 3010
# when a restart is required, and 1 for a failure.
# Restore mode returns nothing.
#
# .NOTES
# Version: 1.0.20261214.0
# Requires an elevated session and 64-bit PowerShell on 64-bit Windows.
# Runs on Windows PowerShell 5.1 and PowerShell 7.
# Only per-machine installations are supported.
# This script supports no positional parameters.

#Requires -Version 5.1
#Requires -RunAsAdministrator

[CmdletBinding(DefaultParameterSetName = 'Capture', SupportsShouldProcess = $true, PositionalBinding = $false)]
[OutputType([string], ParameterSetName = 'Capture')]
[OutputType([pscustomobject], ParameterSetName = 'Repair')]
param (
    [Parameter(ParameterSetName = 'Capture')]
    [ValidateNotNullOrEmpty()]
    [string[]]$ArpKeyName,

    [Parameter(ParameterSetName = 'Capture')]
    [ValidateNotNullOrEmpty()]
    [string]$OutputPath,

    [Parameter(ParameterSetName = 'Capture')]
    [ValidateNotNullOrEmpty()]
    [string[]]$AdditionalSourcePath,

    [Parameter(ParameterSetName = 'Capture')]
    [switch]$IncludeSystemComponent,

    [Parameter(ParameterSetName = 'Capture')]
    [switch]$NoGridView,

    [Parameter(ParameterSetName = 'Repair', Mandatory = $true)]
    [switch]$Repair,

    [Parameter(ParameterSetName = 'Repair')]
    [ValidateNotNullOrEmpty()]
    [string]$KitPath,

    [Parameter(ParameterSetName = 'Repair', Mandatory = $true)]
    [ValidateSet('Install', 'Remove')]
    [string]$Action,

    [Parameter(ParameterSetName = 'Repair')]
    [switch]$AllowMissingRegistration,

    [Parameter(ParameterSetName = 'Restore', Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string]$RestoreBackupPath
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Windows PowerShell 5.1 leaves $PSScriptRoot empty in a param() default when
# powershell.exe -File runs the script, so these defaults are set here.
if (-not $PSBoundParameters.ContainsKey('OutputPath')) {
    $OutputPath = $PSScriptRoot
}
if (-not $PSBoundParameters.ContainsKey('KitPath')) {
    $KitPath = $PSScriptRoot
}

#region Constants
$script:strUninstall64 = 'SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'
$script:strUninstall32 = 'SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall'
$script:strClassesInstaller = 'SOFTWARE\Classes\Installer'
$script:strUserData = 'SOFTWARE\Microsoft\Windows\CurrentVersion\Installer\UserData\S-1-5-18'
$script:strInstallerUpgradeCodes = 'SOFTWARE\Microsoft\Windows\CurrentVersion\Installer\UpgradeCodes'
$script:intContextMachine = 4
$script:intSourceTypeNetwork = 1
$script:intPatchStateAll = 15
$script:intSchemaVersion = 1
$script:arrSuccessExitCode = @(0, 1641, 3010)
$script:arrRestartExitCode = @(1641, 3010)
$script:strLogFile = $null
$script:objCmdlet = $PSCmdlet
$script:objHklm = $null
$script:intExitCode = 0
#endregion Constants


#region Logging and JSON
function Write-KitLog {
    # .SYNOPSIS
    # Writes a progress message to the information stream and the log file.
    #
    # .DESCRIPTION
    # Writes the message to the information stream with the action Continue,
    # or to the warning stream for the level Warning. When a log file is set,
    # the message is also appended to it with a time stamp.
    #
    # .PARAMETER Message
    # The text to write.
    #
    # .PARAMETER Level
    # Info or Warning.
    #
    # .EXAMPLE
    # Write-KitLog -Message 'Copying sources'
    #
    # .INPUTS
    # None.
    #
    # .OUTPUTS
    # None.
    #
    # .NOTES
    # This function is private to this script; its contract is internal.
    # Version: 1.0.20261213.0
    [CmdletBinding()]
    [OutputType([void])]
    param (
        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$Message,

        [ValidateSet('Info', 'Warning')]
        [string]$Level = 'Info'
    )

    if ($Level -eq 'Warning') {
        Write-Warning -Message $Message
    } else {
        Write-Information -MessageData $Message -InformationAction Continue
    }
    if (-not [string]::IsNullOrEmpty($script:strLogFile)) {
        $strLine = ('{0} [{1}] {2}{3}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message, [Environment]::NewLine)
        [System.IO.File]::AppendAllText($script:strLogFile, $strLine, (New-Object -TypeName 'System.Text.UTF8Encoding' -ArgumentList $false))
    }
}


function Write-KitJson {
    # .SYNOPSIS
    # Writes an object to a UTF-8 JSON file without a byte order mark.
    #
    # .DESCRIPTION
    # Converts the object with ConvertTo-Json at depth 12 and writes it with
    # the .NET file API.
    #
    # .PARAMETER InputObject
    # The object to write.
    #
    # .PARAMETER Path
    # The absolute path of the file.
    #
    # .EXAMPLE
    # Write-KitJson -InputObject $objManifest -Path 'D:\Kit\manifest.json'
    #
    # .INPUTS
    # None.
    #
    # .OUTPUTS
    # None.
    #
    # .NOTES
    # This function is private to this script; its contract is internal.
    # Version: 1.0.20261213.0
    [CmdletBinding()]
    [OutputType([void])]
    param (
        [Parameter(Mandatory = $true)]
        [object]$InputObject,

        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    $strJson = ConvertTo-Json -InputObject $InputObject -Depth 12
    [System.IO.File]::WriteAllText($Path, $strJson, (New-Object -TypeName 'System.Text.UTF8Encoding' -ArgumentList $false))
}


function Read-KitJson {
    # .SYNOPSIS
    # Reads a JSON file.
    #
    # .DESCRIPTION
    # Reads the whole file as UTF-8 text and converts it with ConvertFrom-Json.
    #
    # .PARAMETER Path
    # The absolute path of the file.
    #
    # .EXAMPLE
    # $objManifest = Read-KitJson -Path 'D:\Kit\manifest.json'
    #
    # .INPUTS
    # None.
    #
    # .OUTPUTS
    # [System.Management.Automation.PSCustomObject] The converted object.
    #
    # .NOTES
    # This function is private to this script; its contract is internal.
    # Version: 1.0.20261213.0
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param (
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    $strJson = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
    return (ConvertFrom-Json -InputObject $strJson)
}
#endregion Logging and JSON


#region GUID helpers
function Test-GuidString {
    # .SYNOPSIS
    # Tests if a string is a GUID in braces.
    #
    # .DESCRIPTION
    # Returns $true for the form {XXXXXXXX-XXXX-XXXX-XXXX-XXXXXXXXXXXX}.
    #
    # .PARAMETER Value
    # The string to test.
    #
    # .EXAMPLE
    # Test-GuidString -Value '{00000000-0000-0000-0000-000000000000}'
    # # Returns $true.
    #
    # .INPUTS
    # None.
    #
    # .OUTPUTS
    # [System.Boolean] $true when the string is a GUID in braces, else $false.
    #
    # .NOTES
    # This function is private to this script; its contract is internal.
    # Version: 1.0.20261213.0
    [CmdletBinding()]
    [OutputType([bool])]
    param (
        [AllowEmptyString()]
        [AllowNull()]
        [string]$Value
    )

    if ([string]::IsNullOrEmpty($Value)) {
        return $false
    }
    return ($Value -match '^\{[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}\}$')
}


function ConvertTo-PackedGuid {
    # .SYNOPSIS
    # Converts a GUID to the packed form that Windows Installer uses in the
    # registry.
    #
    # .DESCRIPTION
    # Reverses the first three groups and swaps each character pair of the
    # last 16 characters. The result is 32 upper-case characters.
    #
    # .PARAMETER Guid
    # A GUID with or without braces.
    #
    # .EXAMPLE
    # ConvertTo-PackedGuid -Guid '{12345678-ABCD-EF01-2345-6789ABCDEF01}'
    # # Returns 87654321DCBA10FE32547698BADCFE10.
    #
    # .INPUTS
    # None.
    #
    # .OUTPUTS
    # [System.String] The packed GUID.
    #
    # .NOTES
    # This function is private to this script; its contract is internal.
    # Version: 1.0.20261213.0
    [CmdletBinding()]
    [OutputType([string])]
    param (
        [Parameter(Mandatory = $true)]
        [string]$Guid
    )

    $strPlain = $Guid.Trim().Trim('{', '}').Replace('-', '').ToUpperInvariant()
    if ($strPlain.Length -ne 32) {
        throw ('The value "{0}" is not a GUID.' -f $Guid)
    }
    $objBuilder = New-Object -TypeName 'System.Text.StringBuilder'
    foreach ($arrGroup in @(@(0, 8), @(8, 4), @(12, 4))) {
        $arrChars = $strPlain.Substring($arrGroup[0], $arrGroup[1]).ToCharArray()
        [Array]::Reverse($arrChars)
        [void]$objBuilder.Append((New-Object -TypeName 'System.String' -ArgumentList (, $arrChars)))
    }
    for ($intIndex = 16; $intIndex -lt 32; $intIndex += 2) {
        [void]$objBuilder.Append($strPlain[$intIndex + 1])
        [void]$objBuilder.Append($strPlain[$intIndex])
    }
    return $objBuilder.ToString()
}


function ConvertFrom-PackedGuid {
    # .SYNOPSIS
    # Converts a packed Windows Installer GUID to the form {GUID}.
    #
    # .DESCRIPTION
    # The packing transform is its own inverse. This function applies it and
    # adds the braces and hyphens.
    #
    # .PARAMETER PackedGuid
    # 32 hexadecimal characters.
    #
    # .EXAMPLE
    # ConvertFrom-PackedGuid -PackedGuid '87654321DCBA10FE32547698BADCFE10'
    # # Returns {12345678-ABCD-EF01-2345-6789ABCDEF01}.
    #
    # .INPUTS
    # None.
    #
    # .OUTPUTS
    # [System.String] The GUID in braces, or an empty string when the input is
    # not 32 hexadecimal characters.
    #
    # .NOTES
    # This function is private to this script; its contract is internal.
    # Version: 1.0.20261213.0
    [CmdletBinding()]
    [OutputType([string])]
    param (
        [AllowEmptyString()]
        [AllowNull()]
        [string]$PackedGuid
    )

    if ([string]::IsNullOrEmpty($PackedGuid) -or ($PackedGuid -notmatch '^[0-9A-Fa-f]{32}$')) {
        return ''
    }
    $strPlain = ConvertTo-PackedGuid -Guid $PackedGuid
    return ('{{{0}-{1}-{2}-{3}-{4}}}' -f $strPlain.Substring(0, 8), $strPlain.Substring(8, 4), $strPlain.Substring(12, 4), $strPlain.Substring(16, 4), $strPlain.Substring(20, 12))
}
#endregion GUID helpers


#region Registry helpers
function Get-RegistryValueData {
    # .SYNOPSIS
    # Reads one value under HKEY_LOCAL_MACHINE in the 64-bit view.
    #
    # .DESCRIPTION
    # Returns the value data, or $null when the key or the value does not
    # exist. Environment variables in REG_EXPAND_SZ data are expanded.
    #
    # .PARAMETER Path
    # The key path under HKEY_LOCAL_MACHINE.
    #
    # .PARAMETER Name
    # The value name. An empty string reads the default value.
    #
    # .EXAMPLE
    # Get-RegistryValueData -Path 'SOFTWARE\Classes\Installer\Products\X' -Name 'ProductName'
    #
    # .INPUTS
    # None.
    #
    # .OUTPUTS
    # [System.Object] The value data, or $null.
    #
    # .NOTES
    # This function is private to this script; its contract is internal.
    # Version: 1.0.20261213.0
    [CmdletBinding()]
    [OutputType([object])]
    param (
        [Parameter(Mandatory = $true)]
        [string]$Path,

        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$Name
    )

    $objKey = $script:objHklm.OpenSubKey($Path, $false)
    if ($null -eq $objKey) {
        return $null
    }
    try {
        return $objKey.GetValue($Name, $null)
    } finally {
        $objKey.Close()
    }
}


function Test-RegistryKey {
    # .SYNOPSIS
    # Tests if a key exists under HKEY_LOCAL_MACHINE in the 64-bit view.
    #
    # .DESCRIPTION
    # Opens the key read-only and closes it.
    #
    # .PARAMETER Path
    # The key path under HKEY_LOCAL_MACHINE.
    #
    # .EXAMPLE
    # Test-RegistryKey -Path 'SOFTWARE\Classes\Installer\Products\X'
    #
    # .INPUTS
    # None.
    #
    # .OUTPUTS
    # [System.Boolean] $true when the key exists, else $false.
    #
    # .NOTES
    # This function is private to this script; its contract is internal.
    # Version: 1.0.20261213.0
    [CmdletBinding()]
    [OutputType([bool])]
    param (
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    $objKey = $script:objHklm.OpenSubKey($Path, $false)
    if ($null -eq $objKey) {
        return $false
    }
    $objKey.Close()
    return $true
}


function Get-RegistrySubKeyName {
    # .SYNOPSIS
    # Lists the subkey names of a key under HKEY_LOCAL_MACHINE.
    #
    # .DESCRIPTION
    # Streams each subkey name. Streams nothing when the key does not exist.
    #
    # .PARAMETER Path
    # The key path under HKEY_LOCAL_MACHINE.
    #
    # .EXAMPLE
    # $arrNames = @(Get-RegistrySubKeyName -Path 'SOFTWARE\Classes\Installer\Products')
    #
    # .INPUTS
    # None.
    #
    # .OUTPUTS
    # [System.String] One subkey name for each subkey.
    #
    # .NOTES
    # This function is private to this script; its contract is internal.
    # Version: 1.0.20261213.0
    [CmdletBinding()]
    [OutputType([string])]
    param (
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    $objKey = $script:objHklm.OpenSubKey($Path, $false)
    if ($null -eq $objKey) {
        return
    }
    try {
        foreach ($strName in $objKey.GetSubKeyNames()) {
            $strName
        }
    } finally {
        $objKey.Close()
    }
}


function ConvertTo-RegistryValueRecord {
    # .SYNOPSIS
    # Converts one registry value to a record that JSON can hold exactly.
    #
    # .DESCRIPTION
    # Reads the value with no expansion of environment variables. Binary and
    # unknown data become Base64 text, DWORD data an unsigned number, QWORD
    # data unsigned decimal text, and REG_MULTI_SZ data a string array.
    #
    # .PARAMETER Key
    # An open registry key.
    #
    # .PARAMETER Name
    # The value name.
    #
    # .EXAMPLE
    # $objRecord = ConvertTo-RegistryValueRecord -Key $objKey -Name 'Version'
    #
    # .INPUTS
    # None.
    #
    # .OUTPUTS
    # [System.Management.Automation.PSCustomObject] Name, Kind and Data.
    #
    # .NOTES
    # This function is private to this script; its contract is internal.
    # Version: 1.0.20261213.0
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param (
        [Parameter(Mandatory = $true)]
        [Microsoft.Win32.RegistryKey]$Key,

        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$Name
    )

    $strKind = $Key.GetValueKind($Name).ToString()
    $objRaw = $Key.GetValue($Name, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
    $objData = $null
    switch ($strKind) {
        'DWord' {
            $objData = [BitConverter]::ToUInt32([BitConverter]::GetBytes([int32]$objRaw), 0)
        }
        'QWord' {
            $objData = ([BitConverter]::ToUInt64([BitConverter]::GetBytes([int64]$objRaw), 0)).ToString([System.Globalization.CultureInfo]::InvariantCulture)
        }
        'MultiString' {
            if ($null -eq $objRaw) {
                $objData = [string[]]@()
            } else {
                $objData = [string[]]$objRaw
            }
        }
        'String' {
            $objData = [string]$objRaw
        }
        'ExpandString' {
            $objData = [string]$objRaw
        }
        default {
            $strKind = if ($strKind -eq 'Binary') { 'Binary' } else { 'None' }
            if ($objRaw -is [byte[]]) {
                $objData = [Convert]::ToBase64String([byte[]]$objRaw)
            } else {
                $objData = ''
            }
        }
    }
    return [pscustomobject]@{
        Name = $Name
        Kind = $strKind
        Data = $objData
    }
}


function Set-RegistryValueRecord {
    # .SYNOPSIS
    # Writes a record from ConvertTo-RegistryValueRecord to an open key.
    #
    # .DESCRIPTION
    # Converts the record data back to the registry type and writes it.
    #
    # .PARAMETER Key
    # A registry key open for writing.
    #
    # .PARAMETER Record
    # The record with Name, Kind and Data.
    #
    # .EXAMPLE
    # Set-RegistryValueRecord -Key $objKey -Record $objRecord
    #
    # .INPUTS
    # None.
    #
    # .OUTPUTS
    # None.
    #
    # .NOTES
    # This function is private to this script; its contract is internal.
    # Version: 1.0.20261213.0
    [CmdletBinding()]
    [OutputType([void])]
    param (
        [Parameter(Mandatory = $true)]
        [Microsoft.Win32.RegistryKey]$Key,

        [Parameter(Mandatory = $true)]
        [pscustomobject]$Record
    )

    $objValue = $null
    switch ([string]$Record.Kind) {
        'DWord' {
            $objValue = [BitConverter]::ToInt32([BitConverter]::GetBytes([uint32]$Record.Data), 0)
        }
        'QWord' {
            $intUnsigned = [uint64]::Parse([string]$Record.Data, [System.Globalization.CultureInfo]::InvariantCulture)
            $objValue = [BitConverter]::ToInt64([BitConverter]::GetBytes($intUnsigned), 0)
        }
        'MultiString' {
            $listLines = New-Object -TypeName 'System.Collections.Generic.List[string]'
            foreach ($objLine in @($Record.Data)) {
                if ($null -ne $objLine) {
                    $listLines.Add([string]$objLine)
                }
            }
            $objValue = $listLines.ToArray()
        }
        'Binary' {
            $objValue = [Convert]::FromBase64String([string]$Record.Data)
        }
        'None' {
            $objValue = [Convert]::FromBase64String([string]$Record.Data)
        }
        default {
            $objValue = [string]$Record.Data
        }
    }
    $enumKind = [Microsoft.Win32.RegistryValueKind]([string]$Record.Kind)
    $Key.SetValue([string]$Record.Name, $objValue, $enumKind)
}


function Export-RegistryKeyEntry {
    # .SYNOPSIS
    # Exports a key and its values, and optionally all subkeys.
    #
    # .DESCRIPTION
    # Streams one entry for the key and, with Recurse, one entry for each
    # subkey. Each entry has Path, Scope 'Key' and Values. Streams nothing
    # when the key does not exist.
    #
    # .PARAMETER Path
    # The key path under HKEY_LOCAL_MACHINE.
    #
    # .PARAMETER Recurse
    # Also export all subkeys.
    #
    # .EXAMPLE
    # $arrEntries = @(Export-RegistryKeyEntry -Path $strPath -Recurse)
    #
    # .INPUTS
    # None.
    #
    # .OUTPUTS
    # [System.Management.Automation.PSCustomObject] One entry for each key.
    #
    # .NOTES
    # This function is private to this script; its contract is internal.
    # Version: 1.0.20261213.0
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param (
        [Parameter(Mandatory = $true)]
        [string]$Path,

        [switch]$Recurse
    )

    $objKey = $script:objHklm.OpenSubKey($Path, $false)
    if ($null -eq $objKey) {
        return
    }
    $arrSubKeyName = @()
    try {
        $listValues = New-Object -TypeName 'System.Collections.Generic.List[pscustomobject]'
        foreach ($strName in $objKey.GetValueNames()) {
            $listValues.Add((ConvertTo-RegistryValueRecord -Key $objKey -Name $strName))
        }
        [pscustomobject]@{
            Path = $Path
            Scope = 'Key'
            Values = $listValues.ToArray()
        }
        if ($Recurse.IsPresent) {
            $arrSubKeyName = $objKey.GetSubKeyNames()
        }
    } finally {
        $objKey.Close()
    }
    foreach ($strSubKey in $arrSubKeyName) {
        Export-RegistryKeyEntry -Path ($Path + '\' + $strSubKey) -Recurse
    }
}


function Export-RegistryValueEntry {
    # .SYNOPSIS
    # Exports some values of a key that other products share.
    #
    # .DESCRIPTION
    # Streams one entry with Path, Scope 'Values' and the values that exist.
    # Streams nothing when the key or all the values do not exist.
    #
    # .PARAMETER Path
    # The key path under HKEY_LOCAL_MACHINE.
    #
    # .PARAMETER ValueName
    # The value names to export.
    #
    # .EXAMPLE
    # Export-RegistryValueEntry -Path $strComponentKey -ValueName $strPackedCode
    #
    # .INPUTS
    # None.
    #
    # .OUTPUTS
    # [System.Management.Automation.PSCustomObject] The entry.
    #
    # .NOTES
    # This function is private to this script; its contract is internal.
    # Version: 1.0.20261213.0
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param (
        [Parameter(Mandatory = $true)]
        [string]$Path,

        [Parameter(Mandatory = $true)]
        [string[]]$ValueName
    )

    $objKey = $script:objHklm.OpenSubKey($Path, $false)
    if ($null -eq $objKey) {
        return
    }
    try {
        $hashsetExisting = New-Object -TypeName 'System.Collections.Generic.HashSet[string]' -ArgumentList ([StringComparer]::OrdinalIgnoreCase)
        foreach ($strName in $objKey.GetValueNames()) {
            [void]$hashsetExisting.Add($strName)
        }
        $listValues = New-Object -TypeName 'System.Collections.Generic.List[pscustomobject]'
        foreach ($strName in $ValueName) {
            if ($hashsetExisting.Contains($strName)) {
                $listValues.Add((ConvertTo-RegistryValueRecord -Key $objKey -Name $strName))
            }
        }
        if ($listValues.Count -gt 0) {
            [pscustomobject]@{
                Path = $Path
                Scope = 'Values'
                Values = $listValues.ToArray()
            }
        }
    } finally {
        $objKey.Close()
    }
}


function Convert-InstallPathPrefix {
    # .SYNOPSIS
    # Replaces the captured install folder at the start of a path with the
    # local install folder.
    #
    # .DESCRIPTION
    # Component key paths can have a question mark in place of the colon
    # after the drive letter. The comparison treats both forms the same and
    # the result keeps the form of the input.
    #
    # .PARAMETER Text
    # The path to change.
    #
    # .PARAMETER PrefixMap
    # A list of objects with OldPrefix and NewPrefix. The first match is used.
    #
    # .EXAMPLE
    # Convert-InstallPathPrefix -Text 'C:\App\a.dll' -PrefixMap $arrMap
    #
    # .INPUTS
    # None.
    #
    # .OUTPUTS
    # [System.String] The changed path, or the input when no prefix matches.
    #
    # .NOTES
    # This function is private to this script; its contract is internal.
    # Version: 1.0.20261213.0
    [CmdletBinding()]
    [OutputType([string])]
    param (
        [AllowEmptyString()]
        [AllowNull()]
        [string]$Text,

        [AllowEmptyCollection()]
        [object[]]$PrefixMap
    )

    if ([string]::IsNullOrEmpty($Text) -or (@($PrefixMap).Count -eq 0)) {
        return $Text
    }
    $boolQuestionForm = ($Text.Length -ge 2) -and ($Text[1] -eq [char]'?')
    $strNormal = $Text
    if ($boolQuestionForm) {
        $strNormal = $Text.Substring(0, 1) + ':' + $Text.Substring(2)
    }
    foreach ($objPair in @($PrefixMap)) {
        if ($strNormal.StartsWith([string]$objPair.OldPrefix, [StringComparison]::OrdinalIgnoreCase)) {
            $strResult = [string]$objPair.NewPrefix + $strNormal.Substring(([string]$objPair.OldPrefix).Length)
            if ($boolQuestionForm -and ($strResult.Length -ge 2) -and ($strResult[1] -eq [char]':')) {
                $strResult = $strResult.Substring(0, 1) + '?' + $strResult.Substring(2)
            }
            return $strResult
        }
    }
    return $Text
}


function Get-NormalizedFolder {
    # .SYNOPSIS
    # Returns a folder path with one trailing backslash.
    #
    # .DESCRIPTION
    # Returns an empty string for empty input.
    #
    # .PARAMETER Path
    # The folder path.
    #
    # .EXAMPLE
    # Get-NormalizedFolder -Path 'C:\App'
    # # Returns C:\App\
    #
    # .INPUTS
    # None.
    #
    # .OUTPUTS
    # [System.String] The folder path.
    #
    # .NOTES
    # This function is private to this script; its contract is internal.
    # Version: 1.0.20261213.0
    [CmdletBinding()]
    [OutputType([string])]
    param (
        [AllowEmptyString()]
        [AllowNull()]
        [string]$Path
    )

    if ([string]::IsNullOrWhiteSpace($Path)) {
        return ''
    }
    return ($Path.Trim().TrimEnd('\') + '\')
}
#endregion Registry helpers


#region Windows Installer automation
function Get-KitFileHash {
    # .SYNOPSIS
    # Returns the SHA-256 hash of a file as upper case hex.
    #
    # .DESCRIPTION
    # Get-FileHash in Windows PowerShell 5.1 returns nothing under -WhatIf, so
    # the hash is computed with .NET.
    #
    # .PARAMETER Path
    # The full path of the file.
    #
    # .EXAMPLE
    # Get-KitFileHash -Path 'D:\Kit\source\a.msi'
    #
    # .INPUTS
    # None.
    #
    # .OUTPUTS
    # [System.String] The hash.
    #
    # .NOTES
    # This function is private to this script; its contract is internal.
    # Version: 1.0.20261214.0
    [CmdletBinding()]
    [OutputType([string])]
    param (
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    $objSha = [System.Security.Cryptography.SHA256]::Create()
    $objStream = $null
    try {
        $objStream = [System.IO.File]::OpenRead($Path)
        return ([System.BitConverter]::ToString($objSha.ComputeHash($objStream)) -replace '-', '')
    } finally {
        if ($null -ne $objStream) { $objStream.Dispose() }
        $objSha.Dispose()
    }
}


function Invoke-ComMember {
    # .SYNOPSIS
    # Calls a method or reads a property of a COM object by late binding.
    #
    # .DESCRIPTION
    # The WindowsInstaller.Installer objects are reached through
    # Type.InvokeMember, which works the same in Windows PowerShell 5.1 and
    # PowerShell 7.
    #
    # .PARAMETER ComObject
    # The COM object.
    #
    # .PARAMETER Name
    # The method or property name.
    #
    # .PARAMETER MemberType
    # InvokeMethod, GetProperty or SetProperty. For SetProperty, the last
    # item of ArgumentList is the new value.
    #
    # .PARAMETER ArgumentList
    # The arguments.
    #
    # .EXAMPLE
    # Invoke-ComMember -ComObject $objInstaller -Name 'OpenDatabase' -MemberType 'InvokeMethod' -ArgumentList @($strPath, 0)
    #
    # .INPUTS
    # None.
    #
    # .OUTPUTS
    # [System.Object] The return value of the member.
    #
    # .NOTES
    # This function is private to this script; its contract is internal.
    # Version: 1.0.20261214.0
    [CmdletBinding()]
    [OutputType([object])]
    param (
        [Parameter(Mandatory = $true)]
        [object]$ComObject,

        [Parameter(Mandatory = $true)]
        [string]$Name,

        [Parameter(Mandatory = $true)]
        [ValidateSet('InvokeMethod', 'GetProperty', 'SetProperty')]
        [string]$MemberType,

        [AllowNull()]
        [object[]]$ArgumentList = $null
    )

    $enumFlags = [System.Reflection.BindingFlags]$MemberType
    return $ComObject.GetType().InvokeMember($Name, $enumFlags, $null, $ComObject, $ArgumentList)
}


function Remove-ComReference {
    # .SYNOPSIS
    # Releases COM objects.
    #
    # .DESCRIPTION
    # Calls Marshal.FinalReleaseComObject for each COM object in the list and
    # ignores $null and non-COM values.
    #
    # .PARAMETER ComObject
    # The objects to release.
    #
    # .EXAMPLE
    # Remove-ComReference -ComObject @($objView, $objDatabase)
    #
    # .INPUTS
    # None.
    #
    # .OUTPUTS
    # None.
    #
    # .NOTES
    # This function is private to this script; its contract is internal.
    # Version: 1.0.20261213.0
    [CmdletBinding()]
    [OutputType([void])]
    param (
        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]]$ComObject
    )

    foreach ($objItem in @($ComObject)) {
        if (($null -ne $objItem) -and [System.Runtime.InteropServices.Marshal]::IsComObject($objItem)) {
            [void][System.Runtime.InteropServices.Marshal]::FinalReleaseComObject($objItem)
        }
    }
}


function Get-MsiDatabaseColumn {
    # .SYNOPSIS
    # Runs a query on an open MSI database and returns the first column.
    #
    # .DESCRIPTION
    # Streams the text of column 1 of each record.
    #
    # .PARAMETER Database
    # The open Database object.
    #
    # .PARAMETER Query
    # The MSI SQL query.
    #
    # .EXAMPLE
    # @(Get-MsiDatabaseColumn -Database $objDatabase -Query 'SELECT `Cabinet` FROM `Media`')
    #
    # .INPUTS
    # None.
    #
    # .OUTPUTS
    # [System.String] One value for each record.
    #
    # .NOTES
    # This function is private to this script; its contract is internal.
    # Version: 1.0.20261213.0
    [CmdletBinding()]
    [OutputType([string])]
    param (
        [Parameter(Mandatory = $true)]
        [object]$Database,

        [Parameter(Mandatory = $true)]
        [string]$Query
    )

    $objView = $null
    try {
        $objView = Invoke-ComMember -ComObject $Database -Name 'OpenView' -MemberType 'InvokeMethod' -ArgumentList @($Query)
        [void](Invoke-ComMember -ComObject $objView -Name 'Execute' -MemberType 'InvokeMethod')
        while ($true) {
            $objRecord = Invoke-ComMember -ComObject $objView -Name 'Fetch' -MemberType 'InvokeMethod'
            if ($null -eq $objRecord) {
                break
            }
            [string](Invoke-ComMember -ComObject $objRecord -Name 'StringData' -MemberType 'GetProperty' -ArgumentList @(1))
            Remove-ComReference -ComObject @($objRecord)
        }
    } finally {
        if ($null -ne $objView) {
            [void](Invoke-ComMember -ComObject $objView -Name 'Close' -MemberType 'InvokeMethod')
        }
        Remove-ComReference -ComObject @($objView)
    }
}


function Test-MsiPackageSource {
    # .SYNOPSIS
    # Tests if an MSI file is a full source for an installed product.
    #
    # .DESCRIPTION
    # The file is a full source when it is not in the Windows Installer
    # cache folder, its ProductCode and package code match the installed
    # product, every embedded cabinet stream exists, and every external
    # cabinet file exists next to it. An uncompressed package, or a package
    # with a media row that has no cabinet, needs its whole folder.
    #
    # This function does not throw. A file that cannot be read is not a
    # source.
    #
    # .PARAMETER Path
    # The MSI file.
    #
    # .PARAMETER ProductCode
    # The product code in braces.
    #
    # .PARAMETER PackageCode
    # The package code of the installed product in braces, or an empty
    # string to skip that check.
    #
    # .EXAMPLE
    # Test-MsiPackageSource -Path $strFile -ProductCode $strCode -PackageCode $strPackage
    #
    # .INPUTS
    # None.
    #
    # .OUTPUTS
    # [System.Management.Automation.PSCustomObject] Path, Layout (Embedded,
    # External or Folder) and ExternalFiles, or $null when the file is not a
    # full source.
    #
    # .NOTES
    # This function is private to this script; its contract is internal.
    # Version: 1.0.20261213.0
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param (
        [Parameter(Mandatory = $true)]
        [string]$Path,

        [Parameter(Mandatory = $true)]
        [string]$ProductCode,

        [AllowEmptyString()]
        [string]$PackageCode = ''
    )

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return $null
    }
    $strFullPath = (Get-Item -LiteralPath $Path).FullName
    $strInstallerCache = Get-NormalizedFolder -Path (Join-Path -Path $env:SystemRoot -ChildPath 'Installer')
    if ($strFullPath.StartsWith($strInstallerCache, [StringComparison]::OrdinalIgnoreCase)) {
        return $null
    }
    $strFolder = Split-Path -Path $strFullPath -Parent

    $objInstaller = $null
    $objDatabase = $null
    $objSummary = $null
    try {
        $objInstaller = New-Object -ComObject 'WindowsInstaller.Installer'
        $objDatabase = Invoke-ComMember -ComObject $objInstaller -Name 'OpenDatabase' -MemberType 'InvokeMethod' -ArgumentList @($strFullPath, 0)
        $strFileProductCode = @(Get-MsiDatabaseColumn -Database $objDatabase -Query 'SELECT `Value` FROM `Property` WHERE `Property` = ''ProductCode''') | Select-Object -First 1
        if ([string]$strFileProductCode -ne $ProductCode) {
            Write-Verbose -Message ('{0}: ProductCode {1} is not {2}.' -f $strFullPath, $strFileProductCode, $ProductCode)
            return $null
        }
        $objSummary = Invoke-ComMember -ComObject $objDatabase -Name 'SummaryInformation' -MemberType 'GetProperty' -ArgumentList @(0)
        $strRevision = [string](Invoke-ComMember -ComObject $objSummary -Name 'Property' -MemberType 'GetProperty' -ArgumentList @(9))
        $intWordCount = [int](Invoke-ComMember -ComObject $objSummary -Name 'Property' -MemberType 'GetProperty' -ArgumentList @(15))
        if ((-not [string]::IsNullOrEmpty($PackageCode)) -and (-not $strRevision.StartsWith($PackageCode, [StringComparison]::OrdinalIgnoreCase))) {
            Write-Verbose -Message ('{0}: package code {1} is not the installed package code {2}.' -f $strFullPath, $strRevision, $PackageCode)
            return $null
        }

        $hashsetStream = New-Object -TypeName 'System.Collections.Generic.HashSet[string]' -ArgumentList ([StringComparer]::Ordinal)
        foreach ($strStream in @(Get-MsiDatabaseColumn -Database $objDatabase -Query 'SELECT `Name` FROM `_Streams`')) {
            [void]$hashsetStream.Add($strStream)
        }
        $boolNeedsFolder = (($intWordCount -band 2) -eq 0)
        $listExternal = New-Object -TypeName 'System.Collections.Generic.List[string]'
        foreach ($strCabinet in @(Get-MsiDatabaseColumn -Database $objDatabase -Query 'SELECT `Cabinet` FROM `Media`')) {
            if ([string]::IsNullOrEmpty($strCabinet)) {
                $boolNeedsFolder = $true
            } elseif ($strCabinet.StartsWith('#')) {
                if (-not $hashsetStream.Contains($strCabinet.Substring(1))) {
                    Write-Verbose -Message ('{0}: the embedded cabinet {1} is missing.' -f $strFullPath, $strCabinet)
                    return $null
                }
            } else {
                $strCabinetPath = Join-Path -Path $strFolder -ChildPath $strCabinet
                if (-not (Test-Path -LiteralPath $strCabinetPath -PathType Leaf)) {
                    Write-Verbose -Message ('{0}: the external cabinet {1} is missing.' -f $strFullPath, $strCabinet)
                    return $null
                }
                $listExternal.Add($strCabinet)
            }
        }
        $strLayout = 'Embedded'
        if ($boolNeedsFolder) {
            $strLayout = 'Folder'
        } elseif ($listExternal.Count -gt 0) {
            $strLayout = 'External'
        }
        return [pscustomobject]@{
            Path = $strFullPath
            Layout = $strLayout
            ExternalFiles = $listExternal.ToArray()
        }
    } catch {
        Write-Debug -Message ('Test-MsiPackageSource: {0}: {1}' -f $strFullPath, $_.Exception.Message)
        Write-Verbose -Message ('{0} cannot be read as an MSI package.' -f $strFullPath)
        return $null
    } finally {
        Remove-ComReference -ComObject @($objSummary, $objDatabase, $objInstaller)
    }
}


function Test-MspPackageSource {
    # .SYNOPSIS
    # Tests if an MSP file is the package of a patch.
    #
    # .DESCRIPTION
    # Reads the revision number of the summary information, which starts
    # with the patch code. This function does not throw.
    #
    # .PARAMETER Path
    # The MSP file.
    #
    # .PARAMETER PatchCode
    # The patch code in braces.
    #
    # .EXAMPLE
    # Test-MspPackageSource -Path $strFile -PatchCode $strPatchCode
    #
    # .INPUTS
    # None.
    #
    # .OUTPUTS
    # [System.Boolean] $true when the file is the patch, else $false.
    #
    # .NOTES
    # This function is private to this script; its contract is internal.
    # Version: 1.0.20261213.0
    [CmdletBinding()]
    [OutputType([bool])]
    param (
        [Parameter(Mandatory = $true)]
        [string]$Path,

        [Parameter(Mandatory = $true)]
        [string]$PatchCode
    )

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return $false
    }
    $objInstaller = $null
    $objSummary = $null
    try {
        $objInstaller = New-Object -ComObject 'WindowsInstaller.Installer'
        $objSummary = Invoke-ComMember -ComObject $objInstaller -Name 'SummaryInformation' -MemberType 'GetProperty' -ArgumentList @($Path, 0)
        $strRevision = [string](Invoke-ComMember -ComObject $objSummary -Name 'Property' -MemberType 'GetProperty' -ArgumentList @(9))
        return $strRevision.StartsWith($PatchCode, [StringComparison]::OrdinalIgnoreCase)
    } catch {
        Write-Debug -Message ('Test-MspPackageSource: {0}: {1}' -f $Path, $_.Exception.Message)
        return $false
    } finally {
        Remove-ComReference -ComObject @($objSummary, $objInstaller)
    }
}
#endregion Windows Installer automation


#region Product discovery
function Get-ArpEntry {
    # .SYNOPSIS
    # Lists the per-machine Add or Remove Programs entries.
    #
    # .DESCRIPTION
    # Reads the 64-bit and the 32-bit Uninstall keys under
    # HKEY_LOCAL_MACHINE. Skips entries with no DisplayName and update
    # entries (ParentKeyName). Skips hidden entries (SystemComponent = 1)
    # unless IncludeSystemComponent is set. Type is Bundle for a WiX Burn
    # bundle, Msi for a Windows Installer product, else Setup.
    #
    # .PARAMETER IncludeSystemComponent
    # Also list hidden entries.
    #
    # .EXAMPLE
    # $arrEntries = @(Get-ArpEntry)
    #
    # .INPUTS
    # None.
    #
    # .OUTPUTS
    # [System.Management.Automation.PSCustomObject] One object for each entry.
    #
    # .NOTES
    # This function is private to this script; its contract is internal.
    # Version: 1.0.20261213.0
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param (
        [switch]$IncludeSystemComponent
    )

    $arrHive = @(
        [pscustomobject]@{ Path = $script:strUninstall64; Architecture = 'x64' },
        [pscustomobject]@{ Path = $script:strUninstall32; Architecture = 'x86' }
    )
    if (-not [Environment]::Is64BitOperatingSystem) {
        $arrHive = @([pscustomobject]@{ Path = $script:strUninstall64; Architecture = 'x86' })
    }
    foreach ($objHive in $arrHive) {
        $objRoot = $script:objHklm.OpenSubKey($objHive.Path, $false)
        if ($null -eq $objRoot) {
            continue
        }
        try {
            foreach ($strKeyName in $objRoot.GetSubKeyNames()) {
                $objKey = $objRoot.OpenSubKey($strKeyName, $false)
                if ($null -eq $objKey) {
                    continue
                }
                try {
                    $strDisplayName = [string]$objKey.GetValue('DisplayName', '')
                    if ([string]::IsNullOrWhiteSpace($strDisplayName)) {
                        continue
                    }
                    if (-not [string]::IsNullOrEmpty([string]$objKey.GetValue('ParentKeyName', ''))) {
                        continue
                    }
                    $boolHidden = ([string]$objKey.GetValue('SystemComponent', '0') -eq '1')
                    if ($boolHidden -and (-not $IncludeSystemComponent.IsPresent)) {
                        continue
                    }
                    $strBundleCachePath = [string]$objKey.GetValue('BundleCachePath', '')
                    $strBundleUpgradeCode = [string]$objKey.GetValue('BundleUpgradeCode', '')
                    $strType = 'Setup'
                    if ((-not [string]::IsNullOrEmpty($strBundleCachePath)) -or (-not [string]::IsNullOrEmpty($strBundleUpgradeCode))) {
                        $strType = 'Bundle'
                    } elseif (([string]$objKey.GetValue('WindowsInstaller', '0') -eq '1') -and (Test-GuidString -Value $strKeyName)) {
                        $strType = 'Msi'
                    }
                    [pscustomobject]@{
                        DisplayName = $strDisplayName
                        DisplayVersion = [string]$objKey.GetValue('DisplayVersion', '')
                        Publisher = [string]$objKey.GetValue('Publisher', '')
                        Type = $strType
                        Architecture = $objHive.Architecture
                        Hidden = $boolHidden
                        KeyName = $strKeyName
                        RegistryPath = $objHive.Path + '\' + $strKeyName
                        InstallDate = [string]$objKey.GetValue('InstallDate', '')
                        BundleCachePath = $strBundleCachePath
                        UninstallString = [string]$objKey.GetValue('UninstallString', '')
                        QuietUninstallString = [string]$objKey.GetValue('QuietUninstallString', '')
                    }
                } finally {
                    $objKey.Close()
                }
            }
        } finally {
            $objRoot.Close()
        }
    }
}


function Select-ListItem {
    # .SYNOPSIS
    # Lets the user select items in Out-GridView or in a numbered console
    # list.
    #
    # .DESCRIPTION
    # Uses Out-GridView with multiple selection when the command exists and
    # NoGridView is not set. Else prints a numbered list and reads numbers
    # separated by commas, or "all".
    #
    # .PARAMETER InputObject
    # The items.
    #
    # .PARAMETER Title
    # The window title or the console heading.
    #
    # .PARAMETER Property
    # The properties to show.
    #
    # .PARAMETER NoGridView
    # Use the console list.
    #
    # .EXAMPLE
    # $arrSelected = @(Select-ListItem -InputObject $arrEntries -Title 'Select' -Property @('DisplayName'))
    #
    # .INPUTS
    # None.
    #
    # .OUTPUTS
    # [System.Management.Automation.PSCustomObject] The selected items.
    #
    # .NOTES
    # This function is private to this script; its contract is internal.
    # Version: 1.0.20261213.0
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param (
        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [object[]]$InputObject,

        [Parameter(Mandatory = $true)]
        [string]$Title,

        [Parameter(Mandatory = $true)]
        [string[]]$Property,

        [switch]$NoGridView
    )

    $arrItems = @($InputObject)
    if ($arrItems.Count -eq 0) {
        return
    }
    $boolGrid = (-not $NoGridView.IsPresent) -and ($null -ne (Get-Command -Name 'Out-GridView' -ErrorAction SilentlyContinue))
    if ($boolGrid) {
        $hashtableByIndex = @{}
        $listRows = New-Object -TypeName 'System.Collections.Generic.List[pscustomobject]'
        for ($intIndex = 0; $intIndex -lt $arrItems.Count; $intIndex++) {
            $hashtableRow = [ordered]@{ Index = $intIndex + 1 }
            foreach ($strProperty in $Property) {
                $hashtableRow[$strProperty] = $arrItems[$intIndex].$strProperty
            }
            $listRows.Add([pscustomobject]$hashtableRow)
            $hashtableByIndex[$intIndex + 1] = $arrItems[$intIndex]
        }
        foreach ($objRow in @($listRows.ToArray() | Out-GridView -Title $Title -OutputMode Multiple)) {
            $hashtableByIndex[[int]$objRow.Index]
        }
        return
    }

    Write-Information -MessageData $Title -InformationAction Continue
    $listRows = New-Object -TypeName 'System.Collections.Generic.List[pscustomobject]'
    for ($intIndex = 0; $intIndex -lt $arrItems.Count; $intIndex++) {
        $hashtableRow = [ordered]@{ Index = $intIndex + 1 }
        foreach ($strProperty in $Property) {
            $hashtableRow[$strProperty] = $arrItems[$intIndex].$strProperty
        }
        $listRows.Add([pscustomobject]$hashtableRow)
    }
    $listRows.ToArray() | Format-Table -AutoSize | Out-Host
    $strAnswer = Read-Host -Prompt 'Enter the numbers separated by commas, "all", or nothing to cancel'
    if ([string]::IsNullOrWhiteSpace($strAnswer)) {
        return
    }
    if ($strAnswer.Trim() -eq 'all') {
        foreach ($objItem in $arrItems) {
            $objItem
        }
        return
    }
    foreach ($strPart in $strAnswer.Split(',')) {
        $intNumber = 0
        if ([int]::TryParse($strPart.Trim(), [ref]$intNumber) -and ($intNumber -ge 1) -and ($intNumber -le $arrItems.Count)) {
            $arrItems[$intNumber - 1]
        } else {
            Write-KitLog -Message ('"{0}" is not a number in the list and is ignored.' -f $strPart.Trim()) -Level Warning
        }
    }
}


function Get-MsiMachineProduct {
    # .SYNOPSIS
    # Lists the per-machine Windows Installer products.
    #
    # .DESCRIPTION
    # Reads UserData\S-1-5-18\Products and the InstallProperties of each
    # product, and adds the products that exist only under
    # Classes\Installer\Products.
    #
    # .EXAMPLE
    # $arrProducts = @(Get-MsiMachineProduct)
    #
    # .INPUTS
    # None.
    #
    # .OUTPUTS
    # [System.Management.Automation.PSCustomObject] ProductCode, DisplayName,
    # DisplayVersion, Publisher, InstallDate, Hidden.
    #
    # .NOTES
    # This function is private to this script; its contract is internal.
    # Version: 1.0.20261213.0
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param ()

    $hashsetSeen = New-Object -TypeName 'System.Collections.Generic.HashSet[string]' -ArgumentList ([StringComparer]::OrdinalIgnoreCase)
    foreach ($strPacked in @(Get-RegistrySubKeyName -Path ($script:strUserData + '\Products'))) {
        $strProductCode = ConvertFrom-PackedGuid -PackedGuid $strPacked
        if ([string]::IsNullOrEmpty($strProductCode)) {
            continue
        }
        [void]$hashsetSeen.Add($strPacked)
        $strProps = $script:strUserData + '\Products\' + $strPacked + '\InstallProperties'
        [pscustomobject]@{
            ProductCode = $strProductCode
            DisplayName = [string](Get-RegistryValueData -Path $strProps -Name 'DisplayName')
            DisplayVersion = [string](Get-RegistryValueData -Path $strProps -Name 'DisplayVersion')
            Publisher = [string](Get-RegistryValueData -Path $strProps -Name 'Publisher')
            InstallDate = [string](Get-RegistryValueData -Path $strProps -Name 'InstallDate')
            Hidden = ([string](Get-RegistryValueData -Path $strProps -Name 'SystemComponent') -eq '1')
        }
    }
    foreach ($strPacked in @(Get-RegistrySubKeyName -Path ($script:strClassesInstaller + '\Products'))) {
        if ($hashsetSeen.Contains($strPacked)) {
            continue
        }
        $strProductCode = ConvertFrom-PackedGuid -PackedGuid $strPacked
        if ([string]::IsNullOrEmpty($strProductCode)) {
            continue
        }
        [pscustomobject]@{
            ProductCode = $strProductCode
            DisplayName = [string](Get-RegistryValueData -Path ($script:strClassesInstaller + '\Products\' + $strPacked) -Name 'ProductName')
            DisplayVersion = ''
            Publisher = ''
            InstallDate = ''
            Hidden = $true
        }
    }
}


function Get-DependencyProvider {
    # .SYNOPSIS
    # Lists the dependency provider keys under Classes\Installer\Dependencies.
    #
    # .DESCRIPTION
    # WiX bundles and their MSI packages register a provider key whose
    # default value is the bundle id or the product code. Dependents lists
    # the bundles that need the provider.
    #
    # .EXAMPLE
    # $arrProviders = @(Get-DependencyProvider)
    #
    # .INPUTS
    # None.
    #
    # .OUTPUTS
    # [System.Management.Automation.PSCustomObject] ProviderKey, Code and
    # Dependents.
    #
    # .NOTES
    # This function is private to this script; its contract is internal.
    # Version: 1.0.20261213.0
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param ()

    $strRoot = $script:strClassesInstaller + '\Dependencies'
    foreach ($strProvider in @(Get-RegistrySubKeyName -Path $strRoot)) {
        $strPath = $strRoot + '\' + $strProvider
        [pscustomobject]@{
            ProviderKey = $strProvider
            Path = $strPath
            Code = [string](Get-RegistryValueData -Path $strPath -Name '')
            Dependents = @(Get-RegistrySubKeyName -Path ($strPath + '\Dependents'))
        }
    }
}


function Get-MsiPatchRecord {
    # .SYNOPSIS
    # Lists the patches registered for a per-machine product.
    #
    # .DESCRIPTION
    # Reads UserData\S-1-5-18\Products\<packed>\Patches and, for each patch,
    # its cached package and its source list.
    #
    # .PARAMETER PackedProductCode
    # The packed product code.
    #
    # .EXAMPLE
    # $arrPatches = @(Get-MsiPatchRecord -PackedProductCode $strPacked)
    #
    # .INPUTS
    # None.
    #
    # .OUTPUTS
    # [System.Management.Automation.PSCustomObject] One object for each patch.
    #
    # .NOTES
    # This function is private to this script; its contract is internal.
    # Version: 1.0.20261213.0
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param (
        [Parameter(Mandatory = $true)]
        [string]$PackedProductCode
    )

    $strPatchesKey = $script:strUserData + '\Products\' + $PackedProductCode + '\Patches'
    foreach ($strPackedPatch in @(Get-RegistrySubKeyName -Path $strPatchesKey)) {
        $strPatchCode = ConvertFrom-PackedGuid -PackedGuid $strPackedPatch
        if ([string]::IsNullOrEmpty($strPatchCode)) {
            continue
        }
        $strSourceList = $script:strClassesInstaller + '\Patches\' + $strPackedPatch + '\SourceList'
        [pscustomobject]@{
            PatchCode = $strPatchCode
            PackedPatchCode = $strPackedPatch
            DisplayName = [string](Get-RegistryValueData -Path ($strPatchesKey + '\' + $strPackedPatch) -Name 'DisplayName')
            State = [string](Get-RegistryValueData -Path ($strPatchesKey + '\' + $strPackedPatch) -Name 'State')
            LocalPackage = [string](Get-RegistryValueData -Path ($script:strUserData + '\Patches\' + $strPackedPatch) -Name 'LocalPackage')
            PackageName = [string](Get-RegistryValueData -Path $strSourceList -Name 'PackageName')
            SourceFolders = @(Get-SourceListFolder -SourceListPath $strSourceList)
        }
    }
}


function Get-SourceListFolder {
    # .SYNOPSIS
    # Lists the network source folders of a source list key.
    #
    # .DESCRIPTION
    # Streams each folder in the Net subkey and the folder of
    # LastUsedSource when it is a network source. URL and media sources are
    # not returned.
    #
    # .PARAMETER SourceListPath
    # The SourceList key path under HKEY_LOCAL_MACHINE.
    #
    # .EXAMPLE
    # @(Get-SourceListFolder -SourceListPath $strPath)
    #
    # .INPUTS
    # None.
    #
    # .OUTPUTS
    # [System.String] One folder for each source.
    #
    # .NOTES
    # This function is private to this script; its contract is internal.
    # Version: 1.0.20261213.0
    [CmdletBinding()]
    [OutputType([string])]
    param (
        [Parameter(Mandatory = $true)]
        [string]$SourceListPath
    )

    $strLastUsed = [string](Get-RegistryValueData -Path $SourceListPath -Name 'LastUsedSource')
    if ($strLastUsed -match '^n;\d+;(.+)$') {
        $Matches[1]
    }
    $objNet = $script:objHklm.OpenSubKey($SourceListPath + '\Net', $false)
    if ($null -eq $objNet) {
        return
    }
    try {
        foreach ($strName in $objNet.GetValueNames()) {
            $strFolder = [string]$objNet.GetValue($strName, '')
            if (-not [string]::IsNullOrWhiteSpace($strFolder)) {
                $strFolder
            }
        }
    } finally {
        $objNet.Close()
    }
}


function Get-MsiProductRecord {
    # .SYNOPSIS
    # Reads the registry data of a per-machine Windows Installer product.
    #
    # .DESCRIPTION
    # Returns the names, version, package code, package name, transforms
    # list, install folder, source list, Uninstall keys and patches of the
    # product.
    # Throws when the product has no per-machine registration.
    #
    # .PARAMETER ProductCode
    # The product code in braces.
    #
    # .EXAMPLE
    # $objProduct = Get-MsiProductRecord -ProductCode '{00000000-0000-0000-0000-000000000000}'
    #
    # .INPUTS
    # None.
    #
    # .OUTPUTS
    # [System.Management.Automation.PSCustomObject] The product data.
    #
    # .NOTES
    # This function is private to this script; its contract is internal.
    # Version: 1.0.20261214.0
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param (
        [Parameter(Mandatory = $true)]
        [string]$ProductCode
    )

    $strCode = $ProductCode.ToUpperInvariant()
    $strPacked = ConvertTo-PackedGuid -Guid $strCode
    $strClassesProduct = $script:strClassesInstaller + '\Products\' + $strPacked
    $strUserDataProduct = $script:strUserData + '\Products\' + $strPacked
    $strProps = $strUserDataProduct + '\InstallProperties'
    if ((-not (Test-RegistryKey -Path $strClassesProduct)) -and (-not (Test-RegistryKey -Path $strUserDataProduct))) {
        throw ('The product {0} has no per-machine Windows Installer registration on this computer.' -f $strCode)
    }

    $listUninstall = New-Object -TypeName 'System.Collections.Generic.List[string]'
    foreach ($strRoot in @($script:strUninstall64, $script:strUninstall32)) {
        $strCandidate = $strRoot + '\' + $strCode
        if (Test-RegistryKey -Path $strCandidate) {
            $listUninstall.Add($strCandidate)
        } else {
            foreach ($strSubKey in @(Get-RegistrySubKeyName -Path $strRoot)) {
                if ($strSubKey -eq $strCode) {
                    $listUninstall.Add($strRoot + '\' + $strSubKey)
                }
            }
        }
    }

    $strName = [string](Get-RegistryValueData -Path $strClassesProduct -Name 'ProductName')
    if ([string]::IsNullOrEmpty($strName)) {
        $strName = [string](Get-RegistryValueData -Path $strProps -Name 'DisplayName')
    }
    $strVersion = [string](Get-RegistryValueData -Path $strProps -Name 'DisplayVersion')
    if ([string]::IsNullOrEmpty($strVersion)) {
        $objVersion = Get-RegistryValueData -Path $strClassesProduct -Name 'Version'
        if ($null -ne $objVersion) {
            $intVersion = [BitConverter]::ToUInt32([BitConverter]::GetBytes([int32]$objVersion), 0)
            $strVersion = '{0}.{1}.{2}' -f (($intVersion -shr 24) -band 0xFF), (($intVersion -shr 16) -band 0xFF), ($intVersion -band 0xFFFF)
        }
    }
    $strInstallLocation = [string](Get-RegistryValueData -Path $strProps -Name 'InstallLocation')
    if ([string]::IsNullOrEmpty($strInstallLocation) -and ($listUninstall.Count -gt 0)) {
        $strInstallLocation = [string](Get-RegistryValueData -Path $listUninstall[0] -Name 'InstallLocation')
    }
    $strSourceList = $strClassesProduct + '\SourceList'
    $listSourceFolder = New-Object -TypeName 'System.Collections.Generic.List[string]'
    foreach ($strFolder in @(Get-SourceListFolder -SourceListPath $strSourceList)) {
        $listSourceFolder.Add($strFolder)
    }
    $strInstallSource = [string](Get-RegistryValueData -Path $strProps -Name 'InstallSource')
    if (-not [string]::IsNullOrWhiteSpace($strInstallSource)) {
        $listSourceFolder.Add($strInstallSource)
    }

    return [pscustomobject]@{
        ProductCode = $strCode
        PackedProductCode = $strPacked
        ProductName = $strName
        Version = $strVersion
        Publisher = [string](Get-RegistryValueData -Path $strProps -Name 'Publisher')
        PackageCode = ConvertFrom-PackedGuid -PackedGuid ([string](Get-RegistryValueData -Path $strClassesProduct -Name 'PackageCode'))
        PackageName = [string](Get-RegistryValueData -Path $strSourceList -Name 'PackageName')
        Transforms = [string](Get-RegistryValueData -Path $strClassesProduct -Name 'Transforms')
        LocalPackage = [string](Get-RegistryValueData -Path $strProps -Name 'LocalPackage')
        InstallLocation = Get-NormalizedFolder -Path $strInstallLocation
        SourceFolders = $listSourceFolder.ToArray()
        UninstallKeys = $listUninstall.ToArray()
        Patches = @(Get-MsiPatchRecord -PackedProductCode $strPacked)
    }
}


function Get-UpgradeCodeEntry {
    # .SYNOPSIS
    # Finds the upgrade code registrations of a set of products.
    #
    # .DESCRIPTION
    # Scans Classes\Installer\UpgradeCodes and Installer\UpgradeCodes for
    # values named with a packed product code of the set. Streams one object
    # for each key with a match. The keys are shared with other products, so
    # only the matching values are exported.
    #
    # .PARAMETER PackedProductCode
    # The packed product codes.
    #
    # .EXAMPLE
    # $arrUpgrade = @(Get-UpgradeCodeEntry -PackedProductCode $arrPacked)
    #
    # .INPUTS
    # None.
    #
    # .OUTPUTS
    # [System.Management.Automation.PSCustomObject] UpgradeCode,
    # PackedProductCodes and Entry.
    #
    # .NOTES
    # This function is private to this script; its contract is internal.
    # Version: 1.0.20261213.0
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param (
        [Parameter(Mandatory = $true)]
        [string[]]$PackedProductCode
    )

    $hashsetCode = New-Object -TypeName 'System.Collections.Generic.HashSet[string]' -ArgumentList ([StringComparer]::OrdinalIgnoreCase)
    foreach ($strPacked in $PackedProductCode) {
        [void]$hashsetCode.Add($strPacked)
    }
    foreach ($strRoot in @(($script:strClassesInstaller + '\UpgradeCodes'), $script:strInstallerUpgradeCodes)) {
        $objRoot = $script:objHklm.OpenSubKey($strRoot, $false)
        if ($null -eq $objRoot) {
            continue
        }
        try {
            foreach ($strPackedUpgrade in $objRoot.GetSubKeyNames()) {
                $objKey = $objRoot.OpenSubKey($strPackedUpgrade, $false)
                if ($null -eq $objKey) {
                    continue
                }
                $listMatch = New-Object -TypeName 'System.Collections.Generic.List[string]'
                try {
                    foreach ($strValueName in $objKey.GetValueNames()) {
                        if ($hashsetCode.Contains($strValueName)) {
                            $listMatch.Add($strValueName)
                        }
                    }
                } finally {
                    $objKey.Close()
                }
                if ($listMatch.Count -gt 0) {
                    $strPath = $strRoot + '\' + $strPackedUpgrade
                    [pscustomobject]@{
                        UpgradeCode = ConvertFrom-PackedGuid -PackedGuid $strPackedUpgrade
                        PackedProductCodes = $listMatch.ToArray()
                        Entry = Export-RegistryValueEntry -Path $strPath -ValueName $listMatch.ToArray()
                    }
                }
            }
        } finally {
            $objRoot.Close()
        }
    }
}


function Get-ComponentValueEntry {
    # .SYNOPSIS
    # Exports the component key values that belong to a set of products.
    #
    # .DESCRIPTION
    # Scans UserData\S-1-5-18\Components once. Each component key has one
    # value for each product that uses the component; the value name is the
    # packed product code and the data is the key path. Streams one entry for
    # each component key with a value of the set.
    #
    # .PARAMETER PackedProductCode
    # The packed product codes.
    #
    # .EXAMPLE
    # $arrEntries = @(Get-ComponentValueEntry -PackedProductCode $arrPacked)
    #
    # .INPUTS
    # None.
    #
    # .OUTPUTS
    # [System.Management.Automation.PSCustomObject] One entry with Scope
    # 'Values' for each component key.
    #
    # .NOTES
    # This function is private to this script; its contract is internal.
    # Version: 1.0.20261213.0
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param (
        [Parameter(Mandatory = $true)]
        [string[]]$PackedProductCode
    )

    $hashsetCode = New-Object -TypeName 'System.Collections.Generic.HashSet[string]' -ArgumentList ([StringComparer]::OrdinalIgnoreCase)
    foreach ($strPacked in $PackedProductCode) {
        [void]$hashsetCode.Add($strPacked)
    }
    $strRoot = $script:strUserData + '\Components'
    $objRoot = $script:objHklm.OpenSubKey($strRoot, $false)
    if ($null -eq $objRoot) {
        return
    }
    try {
        foreach ($strComponent in $objRoot.GetSubKeyNames()) {
            $objKey = $objRoot.OpenSubKey($strComponent, $false)
            if ($null -eq $objKey) {
                continue
            }
            try {
                $listValues = New-Object -TypeName 'System.Collections.Generic.List[pscustomobject]'
                foreach ($strValueName in $objKey.GetValueNames()) {
                    if ($hashsetCode.Contains($strValueName)) {
                        $listValues.Add((ConvertTo-RegistryValueRecord -Key $objKey -Name $strValueName))
                    }
                }
                if ($listValues.Count -gt 0) {
                    [pscustomobject]@{
                        Path = $strRoot + '\' + $strComponent
                        Scope = 'Values'
                        Values = $listValues.ToArray()
                    }
                }
            } finally {
                $objKey.Close()
            }
        }
    } finally {
        $objRoot.Close()
    }
}
#endregion Product discovery


#region Source finder
function Get-PackageCacheRoot {
    # .SYNOPSIS
    # Returns the Burn package cache folders that exist on this computer.
    #
    # .DESCRIPTION
    # Returns the default folder %ProgramData%\Package Cache and each folder
    # that a WiX Burn policy sets in HKLM\SOFTWARE\Policies\WiX\Burn. WiX
    # 3.9 and later read the value PackageCache. The WiX payload cache
    # design documents the value CacheLocation. A folder that does not exist
    # is skipped. Each folder is returned one time, with a trailing
    # backslash.
    #
    # .EXAMPLE
    # @(Get-PackageCacheRoot)
    #
    # .INPUTS
    # None.
    #
    # .OUTPUTS
    # [System.String] One folder for each existing package cache.
    #
    # .NOTES
    # This function is private to this script; its contract is internal.
    # Version: 1.0.20261214.0
    [CmdletBinding()]
    [OutputType([string])]
    param ()

    $listCandidate = New-Object -TypeName 'System.Collections.Generic.List[string]'
    $listCandidate.Add((Join-Path -Path $env:ProgramData -ChildPath 'Package Cache'))
    foreach ($strName in @('PackageCache', 'CacheLocation')) {
        $strValue = [string](Get-RegistryValueData -Path 'SOFTWARE\Policies\WiX\Burn' -Name $strName)
        if (-not [string]::IsNullOrWhiteSpace($strValue)) {
            $listCandidate.Add([Environment]::ExpandEnvironmentVariables($strValue))
        }
    }
    $hashsetSeen = New-Object -TypeName 'System.Collections.Generic.HashSet[string]' -ArgumentList ([StringComparer]::OrdinalIgnoreCase)
    foreach ($strFolder in $listCandidate) {
        if (-not (Test-Path -LiteralPath $strFolder -PathType Container)) {
            continue
        }
        $strNormal = Get-NormalizedFolder -Path $strFolder
        if ($hashsetSeen.Add($strNormal)) {
            $strNormal
        }
    }
}


function Get-VendorCacheRoot {
    # .SYNOPSIS
    # Returns the vendor cache folders that exist on this computer.
    #
    # .DESCRIPTION
    # Some multi-MSI suites keep their component packages in a vendor folder
    # under ProgramData. The list holds the folders that are known to hold
    # such packages; a folder that does not exist is skipped.
    #
    # .EXAMPLE
    # @(Get-VendorCacheRoot)
    #
    # .INPUTS
    # None.
    #
    # .OUTPUTS
    # [System.String] One folder for each existing vendor cache.
    #
    # .NOTES
    # This function is private to this script; its contract is internal.
    # Version: 1.0.20261213.0
    [CmdletBinding()]
    [OutputType([string])]
    param ()

    foreach ($strFolder in @(
            (Join-Path -Path $env:ProgramData -ChildPath 'Citrix'),
            (Join-Path -Path $env:ProgramData -ChildPath 'VMware')
        )) {
        if (Test-Path -LiteralPath $strFolder -PathType Container) {
            $strFolder
        }
    }
}


function Find-MsiProductSource {
    # .SYNOPSIS
    # Finds a full source package for an installed product.
    #
    # .DESCRIPTION
    # Searches, in this order: the Burn package caches that
    # Get-PackageCacheRoot returns (folders named for the
    # product code, source list folders in the cache, and files with the
    # package name), the vendor cache folders and AdditionalSourcePath (files
    # with the package name, then every MSI file in AdditionalSourcePath),
    # and the source list folders and install source of the product. Each
    # candidate is checked with Test-MsiPackageSource. The cached copy in the
    # Windows Installer folder is never used.
    #
    # .PARAMETER Product
    # A record from Get-MsiProductRecord.
    #
    # .PARAMETER AdditionalSourcePath
    # More folders to search.
    #
    # .EXAMPLE
    # $objSource = Find-MsiProductSource -Product $objProduct -AdditionalSourcePath $arrPaths
    #
    # .INPUTS
    # None.
    #
    # .OUTPUTS
    # [System.Management.Automation.PSCustomObject] The result of
    # Test-MsiPackageSource with an added Origin, or $null when no source
    # exists.
    #
    # .NOTES
    # This function is private to this script; its contract is internal.
    # Version: 1.0.20261214.0
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param (
        [Parameter(Mandatory = $true)]
        [pscustomobject]$Product,

        [AllowEmptyCollection()]
        [string[]]$AdditionalSourcePath = @()
    )

    $listCandidate = New-Object -TypeName 'System.Collections.Generic.List[pscustomobject]'
    $strPackageName = [string]$Product.PackageName

    foreach ($strPackageCache in @(Get-PackageCacheRoot)) {
        $strPackageCacheNormal = $strPackageCache
        foreach ($objFolder in @(Get-ChildItem -LiteralPath $strPackageCache -Directory -ErrorAction SilentlyContinue)) {
            if ($objFolder.Name.StartsWith([string]$Product.ProductCode, [StringComparison]::OrdinalIgnoreCase)) {
                foreach ($objFile in @(Get-ChildItem -LiteralPath $objFolder.FullName -Filter '*.msi' -File -Recurse -ErrorAction SilentlyContinue)) {
                    $listCandidate.Add([pscustomobject]@{ Path = $objFile.FullName; Origin = 'PackageCache' })
                }
            }
        }
        foreach ($strFolder in @($Product.SourceFolders)) {
            $strNormal = Get-NormalizedFolder -Path ([string]$strFolder)
            if ($strNormal.StartsWith($strPackageCacheNormal, [StringComparison]::OrdinalIgnoreCase) -and (-not [string]::IsNullOrEmpty($strPackageName))) {
                $listCandidate.Add([pscustomobject]@{ Path = (Join-Path -Path $strNormal -ChildPath $strPackageName); Origin = 'PackageCache' })
            }
        }
        if (-not [string]::IsNullOrEmpty($strPackageName)) {
            foreach ($objFile in @(Get-ChildItem -LiteralPath $strPackageCache -Filter $strPackageName -File -Recurse -Depth 3 -ErrorAction SilentlyContinue)) {
                $listCandidate.Add([pscustomobject]@{ Path = $objFile.FullName; Origin = 'PackageCache' })
            }
        }
    }

    $listVendorRoot = New-Object -TypeName 'System.Collections.Generic.List[pscustomobject]'
    foreach ($strRoot in @(Get-VendorCacheRoot)) {
        $listVendorRoot.Add([pscustomobject]@{ Path = $strRoot; Origin = 'VendorCache'; ScanAll = $false })
    }
    foreach ($strRoot in @($AdditionalSourcePath)) {
        if (Test-Path -LiteralPath $strRoot -PathType Container) {
            $listVendorRoot.Add([pscustomobject]@{ Path = (Get-Item -LiteralPath $strRoot).FullName; Origin = 'AdditionalSourcePath'; ScanAll = $true })
        } else {
            Write-KitLog -Message ('The folder {0} does not exist and is skipped.' -f $strRoot) -Level Warning
        }
    }
    foreach ($objRoot in $listVendorRoot) {
        if (-not [string]::IsNullOrEmpty($strPackageName)) {
            foreach ($objFile in @(Get-ChildItem -LiteralPath $objRoot.Path -Filter $strPackageName -File -Recurse -ErrorAction SilentlyContinue)) {
                $listCandidate.Add([pscustomobject]@{ Path = $objFile.FullName; Origin = $objRoot.Origin })
            }
        }
        if ($objRoot.ScanAll) {
            foreach ($objFile in @(Get-ChildItem -LiteralPath $objRoot.Path -Filter '*.msi' -File -Recurse -ErrorAction SilentlyContinue)) {
                $listCandidate.Add([pscustomobject]@{ Path = $objFile.FullName; Origin = $objRoot.Origin })
            }
        }
    }

    if (-not [string]::IsNullOrEmpty($strPackageName)) {
        foreach ($strFolder in @($Product.SourceFolders)) {
            $strNormal = Get-NormalizedFolder -Path ([Environment]::ExpandEnvironmentVariables([string]$strFolder))
            if (-not [string]::IsNullOrEmpty($strNormal)) {
                $listCandidate.Add([pscustomobject]@{ Path = ($strNormal + $strPackageName); Origin = 'SourceList' })
            }
        }
    }

    $hashsetTried = New-Object -TypeName 'System.Collections.Generic.HashSet[string]' -ArgumentList ([StringComparer]::OrdinalIgnoreCase)
    foreach ($objCandidate in $listCandidate) {
        if (-not $hashsetTried.Add([string]$objCandidate.Path)) {
            continue
        }
        Write-Verbose -Message ('Checking source {0}' -f $objCandidate.Path)
        $objResult = Test-MsiPackageSource -Path ([string]$objCandidate.Path) -ProductCode ([string]$Product.ProductCode) -PackageCode ([string]$Product.PackageCode)
        if ($null -ne $objResult) {
            $objResult | Add-Member -MemberType NoteProperty -Name 'Origin' -Value $objCandidate.Origin
            return $objResult
        }
    }
    return $null
}


function Find-MspPatchSource {
    # .SYNOPSIS
    # Finds the package of a patch.
    #
    # .DESCRIPTION
    # Searches the Burn package cache folders named for the patch code, the
    # source list of the patch, and the cached patch package. Windows
    # Installer keeps the whole patch package in its cache, so the cached
    # copy is a valid source for a patch.
    #
    # .PARAMETER Patch
    # A record from Get-MsiPatchRecord.
    #
    # .EXAMPLE
    # $objSource = Find-MspPatchSource -Patch $objPatch
    #
    # .INPUTS
    # None.
    #
    # .OUTPUTS
    # [System.Management.Automation.PSCustomObject] Path and Origin, or $null.
    #
    # .NOTES
    # This function is private to this script; its contract is internal.
    # Version: 1.0.20261214.0
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param (
        [Parameter(Mandatory = $true)]
        [pscustomobject]$Patch
    )

    $listCandidate = New-Object -TypeName 'System.Collections.Generic.List[pscustomobject]'
    foreach ($strPackageCache in @(Get-PackageCacheRoot)) {
        foreach ($objFolder in @(Get-ChildItem -LiteralPath $strPackageCache -Directory -ErrorAction SilentlyContinue)) {
            if ($objFolder.Name.StartsWith([string]$Patch.PatchCode, [StringComparison]::OrdinalIgnoreCase)) {
                foreach ($objFile in @(Get-ChildItem -LiteralPath $objFolder.FullName -Filter '*.msp' -File -Recurse -ErrorAction SilentlyContinue)) {
                    $listCandidate.Add([pscustomobject]@{ Path = $objFile.FullName; Origin = 'PackageCache' })
                }
            }
        }
    }
    if (-not [string]::IsNullOrEmpty([string]$Patch.PackageName)) {
        foreach ($strFolder in @($Patch.SourceFolders)) {
            $strNormal = Get-NormalizedFolder -Path ([Environment]::ExpandEnvironmentVariables([string]$strFolder))
            if (-not [string]::IsNullOrEmpty($strNormal)) {
                $listCandidate.Add([pscustomobject]@{ Path = ($strNormal + [string]$Patch.PackageName); Origin = 'SourceList' })
            }
        }
    }
    if (-not [string]::IsNullOrEmpty([string]$Patch.LocalPackage)) {
        $listCandidate.Add([pscustomobject]@{ Path = [string]$Patch.LocalPackage; Origin = 'InstallerCache' })
    }
    foreach ($objCandidate in $listCandidate) {
        if (Test-MspPackageSource -Path ([string]$objCandidate.Path) -PatchCode ([string]$Patch.PatchCode)) {
            return $objCandidate
        }
    }
    return $null
}
#endregion Source finder


#region Kit files
function Copy-KitFile {
    # .SYNOPSIS
    # Copies a file into the kit and returns its hash record.
    #
    # .DESCRIPTION
    # Creates the target folder, copies the file and computes the SHA-256
    # hash of the copy.
    #
    # .PARAMETER SourcePath
    # The file to copy.
    #
    # .PARAMETER KitRoot
    # The kit folder.
    #
    # .PARAMETER RelativePath
    # The path of the copy, relative to the kit folder.
    #
    # .EXAMPLE
    # Copy-KitFile -SourcePath $strFile -KitRoot $strKit -RelativePath 'source\{X}\a.msi'
    #
    # .INPUTS
    # None.
    #
    # .OUTPUTS
    # [System.Management.Automation.PSCustomObject] RelativePath and Sha256.
    #
    # .NOTES
    # This function is private to this script; its contract is internal.
    # Version: 1.0.20261213.0
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param (
        [Parameter(Mandatory = $true)]
        [string]$SourcePath,

        [Parameter(Mandatory = $true)]
        [string]$KitRoot,

        [Parameter(Mandatory = $true)]
        [string]$RelativePath
    )

    $strTarget = Join-Path -Path $KitRoot -ChildPath $RelativePath
    [void][System.IO.Directory]::CreateDirectory((Split-Path -Path $strTarget -Parent))
    [System.IO.File]::Copy($SourcePath, $strTarget, $true)
    return [pscustomobject]@{
        RelativePath = $RelativePath
        Sha256 = (Get-KitFileHash -Path $strTarget)
    }
}


function Copy-KitFolder {
    # .SYNOPSIS
    # Copies all files of a folder tree into the kit.
    #
    # .DESCRIPTION
    # Streams one hash record for each copied file. A file named
    # RenameFrom is copied with the name RenameTo.
    #
    # .PARAMETER SourceFolder
    # The folder to copy.
    #
    # .PARAMETER KitRoot
    # The kit folder.
    #
    # .PARAMETER RelativeFolder
    # The target folder, relative to the kit folder.
    #
    # .PARAMETER RenameFrom
    # The full path of a file to rename, or an empty string.
    #
    # .PARAMETER RenameTo
    # The new file name.
    #
    # .EXAMPLE
    # @(Copy-KitFolder -SourceFolder $strFolder -KitRoot $strKit -RelativeFolder 'source\{X}')
    #
    # .INPUTS
    # None.
    #
    # .OUTPUTS
    # [System.Management.Automation.PSCustomObject] One record for each file.
    #
    # .NOTES
    # This function is private to this script; its contract is internal.
    # Version: 1.0.20261213.0
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param (
        [Parameter(Mandatory = $true)]
        [string]$SourceFolder,

        [Parameter(Mandatory = $true)]
        [string]$KitRoot,

        [Parameter(Mandatory = $true)]
        [string]$RelativeFolder,

        [AllowEmptyString()]
        [string]$RenameFrom = '',

        [AllowEmptyString()]
        [string]$RenameTo = ''
    )

    $strSourceRoot = Get-NormalizedFolder -Path (Get-Item -LiteralPath $SourceFolder).FullName
    foreach ($objFile in @(Get-ChildItem -LiteralPath $strSourceRoot -File -Recurse)) {
        $strRelative = $objFile.FullName.Substring($strSourceRoot.Length)
        if ((-not [string]::IsNullOrEmpty($RenameFrom)) -and ($objFile.FullName -eq $RenameFrom) -and (-not [string]::IsNullOrEmpty($RenameTo))) {
            $intSlash = $strRelative.LastIndexOf('\')
            if ($intSlash -ge 0) {
                $strRelative = $strRelative.Substring(0, $intSlash + 1) + $RenameTo
            } else {
                $strRelative = $RenameTo
            }
        }
        Copy-KitFile -SourcePath $objFile.FullName -KitRoot $KitRoot -RelativePath (Join-Path -Path $RelativeFolder -ChildPath $strRelative)
    }
}


function Get-KitFolderName {
    # .SYNOPSIS
    # Builds the kit folder name <Name>_<Version>_repair.
    #
    # .DESCRIPTION
    # Removes spaces and characters that a file name cannot hold, and limits
    # the length.
    #
    # .PARAMETER Name
    # The application name.
    #
    # .PARAMETER Version
    # The application version.
    #
    # .EXAMPLE
    # Get-KitFolderName -Name 'Contoso App' -Version '5.2.0'
    # # Returns ContosoApp_5.2.0_repair.
    #
    # .INPUTS
    # None.
    #
    # .OUTPUTS
    # [System.String] The folder name.
    #
    # .NOTES
    # This function is private to this script; its contract is internal.
    # Version: 1.0.20261213.0
    [CmdletBinding()]
    [OutputType([string])]
    param (
        [Parameter(Mandatory = $true)]
        [string]$Name,

        [AllowEmptyString()]
        [string]$Version = ''
    )

    $hashsetInvalid = New-Object -TypeName 'System.Collections.Generic.HashSet[char]'
    foreach ($charItem in [System.IO.Path]::GetInvalidFileNameChars()) {
        [void]$hashsetInvalid.Add($charItem)
    }
    [void]$hashsetInvalid.Add([char]' ')
    $objBuilder = New-Object -TypeName 'System.Text.StringBuilder'
    foreach ($charItem in $Name.ToCharArray()) {
        if (-not $hashsetInvalid.Contains($charItem)) {
            [void]$objBuilder.Append($charItem)
        }
    }
    $strName = $objBuilder.ToString()
    if ($strName.Length -gt 80) {
        $strName = $strName.Substring(0, 80)
    }
    [void]$objBuilder.Clear()
    foreach ($charItem in $Version.ToCharArray()) {
        if (-not $hashsetInvalid.Contains($charItem)) {
            [void]$objBuilder.Append($charItem)
        }
    }
    $strVersion = $objBuilder.ToString()
    if ([string]::IsNullOrEmpty($strVersion)) {
        return ('{0}_repair' -f $strName)
    }
    return ('{0}_{1}_repair' -f $strName, $strVersion)
}
#endregion Kit files


#region Capture
function New-MsiRepairKit {
    # .SYNOPSIS
    # Captures the selected applications into a repair kit folder.
    #
    # .DESCRIPTION
    # Resolves the selection to Windows Installer products, finds a full
    # source for each product and patch, exports the registry data, copies
    # the packages and writes the manifest and the two repair scripts. No
    # folder is written when one product or patch has no usable source.
    #
    # .PARAMETER ArpKeyName
    # Uninstall key names to capture with no selection window.
    #
    # .PARAMETER OutputPath
    # The folder that gets the kit folder.
    #
    # .PARAMETER AdditionalSourcePath
    # More folders to search for packages.
    #
    # .PARAMETER IncludeSystemComponent
    # Also show hidden entries.
    #
    # .PARAMETER NoGridView
    # Use the console list.
    #
    # .EXAMPLE
    # New-MsiRepairKit -OutputPath 'D:\Kits'
    #
    # .INPUTS
    # None.
    #
    # .OUTPUTS
    # [System.String] The kit folder path.
    #
    # .NOTES
    # This function is private to this script; its contract is internal.
    # Version: 1.0.20261214.0
    [CmdletBinding()]
    [OutputType([string])]
    param (
        [AllowEmptyCollection()]
        [string[]]$ArpKeyName = @(),

        [Parameter(Mandatory = $true)]
        [string]$OutputPath,

        [AllowEmptyCollection()]
        [string[]]$AdditionalSourcePath = @(),

        [switch]$IncludeSystemComponent,

        [switch]$NoGridView
    )

    $arrAllEntry = @(Get-ArpEntry -IncludeSystemComponent)
    $listSelected = New-Object -TypeName 'System.Collections.Generic.List[pscustomobject]'
    $boolInteractive = (@($ArpKeyName).Count -eq 0)
    if ($boolInteractive) {
        $arrShown = @($arrAllEntry | Where-Object { $IncludeSystemComponent.IsPresent -or (-not $_.Hidden) } | Sort-Object -Property 'DisplayName')
        foreach ($objItem in @(Select-ListItem -InputObject $arrShown -Title 'Select the applications to capture' -Property @('DisplayName', 'DisplayVersion', 'Publisher', 'Type', 'Architecture', 'KeyName') -NoGridView:$NoGridView)) {
            $listSelected.Add($objItem)
        }
    } else {
        foreach ($strKeyName in $ArpKeyName) {
            $arrMatch = @($arrAllEntry | Where-Object { $_.KeyName -eq $strKeyName })
            if ($arrMatch.Count -eq 0) {
                if (Test-GuidString -Value $strKeyName) {
                    $listSelected.Add([pscustomobject]@{
                            DisplayName = $strKeyName; DisplayVersion = ''; Publisher = ''; Type = 'Msi'; Architecture = ''
                            Hidden = $true; KeyName = $strKeyName.ToUpperInvariant(); RegistryPath = ''; InstallDate = ''
                            BundleCachePath = ''; UninstallString = ''; QuietUninstallString = ''
                        })
                } else {
                    throw ('No Uninstall entry has the key name {0}.' -f $strKeyName)
                }
            } else {
                foreach ($objMatch in $arrMatch) {
                    $listSelected.Add($objMatch)
                }
            }
        }
    }
    if ($listSelected.Count -eq 0) {
        Write-KitLog -Message 'Nothing was selected. No kit was written.' -Level Warning
        return
    }

    $listParent = New-Object -TypeName 'System.Collections.Generic.List[pscustomobject]'
    $listProductCode = New-Object -TypeName 'System.Collections.Generic.List[string]'
    $arrProvider = @(Get-DependencyProvider)
    foreach ($objEntry in $listSelected) {
        switch ($objEntry.Type) {
            'Msi' {
                $strCode = ([string]$objEntry.KeyName).ToUpperInvariant()
                if (-not $listProductCode.Contains($strCode)) {
                    $listProductCode.Add($strCode)
                }
                foreach ($objProvider in @($arrProvider | Where-Object { $_.Code -eq $strCode })) {
                    foreach ($strDependent in @($objProvider.Dependents)) {
                        if (@($arrAllEntry | Where-Object { ($_.KeyName -eq $strDependent) -and ($_.Type -eq 'Bundle') }).Count -gt 0) {
                            Write-KitLog -Message ('{0} is a package of the bundle {1}. Capture the bundle to also repair the bundle registration.' -f $objEntry.DisplayName, $strDependent) -Level Warning
                        }
                    }
                }
            }
            'Bundle' {
                $listBundleProduct = New-Object -TypeName 'System.Collections.Generic.List[string]'
                foreach ($objProvider in $arrProvider) {
                    if ((Test-GuidString -Value $objProvider.Code) -and ($objProvider.Code -ne $objEntry.KeyName)) {
                        foreach ($strDependent in @($objProvider.Dependents)) {
                            if ($strDependent -eq $objEntry.KeyName) {
                                $strCode = ([string]$objProvider.Code).ToUpperInvariant()
                                $boolRegistered = Test-RegistryKey -Path ($script:strClassesInstaller + '\Products\' + (ConvertTo-PackedGuid -Guid $strCode))
                                if ($boolRegistered -and (-not $listBundleProduct.Contains($strCode))) {
                                    $listBundleProduct.Add($strCode)
                                }
                            }
                        }
                    }
                }
                if ($listBundleProduct.Count -eq 0) {
                    throw ('The bundle {0} registers no installed MSI package. This script repairs only Windows Installer packages.' -f $objEntry.DisplayName)
                }
                foreach ($strCode in $listBundleProduct) {
                    if (-not $listProductCode.Contains($strCode)) {
                        $listProductCode.Add($strCode)
                    }
                }
                $listParent.Add([pscustomobject]@{ Entry = $objEntry; ProductCodes = $listBundleProduct.ToArray() })
            }
            default {
                $listSetupProduct = New-Object -TypeName 'System.Collections.Generic.List[string]'
                if ($boolInteractive) {
                    $arrCandidate = @(Get-MsiMachineProduct | Where-Object { (-not [string]::IsNullOrEmpty($objEntry.Publisher)) -and ($_.Publisher -eq $objEntry.Publisher) } | Sort-Object -Property 'DisplayName')
                    if ($arrCandidate.Count -eq 0) {
                        $arrCandidate = @(Get-MsiMachineProduct | Sort-Object -Property 'DisplayName')
                    }
                    $strTitle = 'Select the Windows Installer products of {0}' -f $objEntry.DisplayName
                    foreach ($objProduct in @(Select-ListItem -InputObject $arrCandidate -Title $strTitle -Property @('DisplayName', 'DisplayVersion', 'Publisher', 'InstallDate', 'Hidden', 'ProductCode') -NoGridView:$NoGridView)) {
                        $strCode = ([string]$objProduct.ProductCode).ToUpperInvariant()
                        $listSetupProduct.Add($strCode)
                        if (-not $listProductCode.Contains($strCode)) {
                            $listProductCode.Add($strCode)
                        }
                    }
                } else {
                    Write-KitLog -Message ('{0} is a setup program entry. Only the product codes given in ArpKeyName are captured for it.' -f $objEntry.DisplayName) -Level Warning
                }
                $listParent.Add([pscustomobject]@{ Entry = $objEntry; ProductCodes = $listSetupProduct.ToArray() })
            }
        }
    }
    if ($listProductCode.Count -eq 0) {
        throw 'The selection holds no Windows Installer product. No kit was written.'
    }
    foreach ($objParent in $listParent) {
        if ($objParent.Entry.Type -eq 'Setup') {
            $arrOwned = @($listParent | Where-Object { $_.Entry.KeyName -ne $objParent.Entry.KeyName })
            if ((@($objParent.ProductCodes).Count -eq 0) -and ($arrOwned.Count -eq 0)) {
                $objParent.ProductCodes = $listProductCode.ToArray()
            }
        }
    }

    Write-KitLog -Message ('Reading {0} product(s).' -f $listProductCode.Count)
    $listProduct = New-Object -TypeName 'System.Collections.Generic.List[pscustomobject]'
    foreach ($strCode in $listProductCode) {
        $listProduct.Add((Get-MsiProductRecord -ProductCode $strCode))
    }

    $listMissing = New-Object -TypeName 'System.Collections.Generic.List[string]'
    $hashtableSource = @{}
    $hashtablePatchSource = @{}
    foreach ($objProduct in $listProduct) {
        Write-KitLog -Message ('Finding the source of {0} {1}.' -f $objProduct.ProductName, $objProduct.Version)
        $objSource = Find-MsiProductSource -Product $objProduct -AdditionalSourcePath $AdditionalSourcePath
        if ($null -eq $objSource) {
            $listMissing.Add(('{0} {1} {2} (package {3})' -f $objProduct.ProductName, $objProduct.Version, $objProduct.ProductCode, $objProduct.PackageName))
        } else {
            $hashtableSource[$objProduct.ProductCode] = $objSource
            Write-KitLog -Message ('  {0} ({1}, {2})' -f $objSource.Path, $objSource.Origin, $objSource.Layout)
        }
        foreach ($objPatch in @($objProduct.Patches)) {
            $objPatchSource = Find-MspPatchSource -Patch $objPatch
            if ($null -eq $objPatchSource) {
                $listMissing.Add(('patch {0} {1} of {2}' -f $objPatch.DisplayName, $objPatch.PatchCode, $objProduct.ProductName))
            } else {
                $hashtablePatchSource[$objPatch.PatchCode] = $objPatchSource
            }
        }
    }
    if ($listMissing.Count -gt 0) {
        $strList = ($listMissing.ToArray() | ForEach-Object { '  - ' + $_ }) -join [Environment]::NewLine
        throw ('No usable full source exists for:{0}{1}{0}No kit was written. Give a folder with the full packages in AdditionalSourcePath.' -f [Environment]::NewLine, $strList)
    }

    Write-KitLog -Message 'Exporting the registry data.'
    $listEntry = New-Object -TypeName 'System.Collections.Generic.List[pscustomobject]'
    $listPacked = New-Object -TypeName 'System.Collections.Generic.List[string]'
    foreach ($objProduct in $listProduct) {
        $listPacked.Add($objProduct.PackedProductCode)
        $listPath = New-Object -TypeName 'System.Collections.Generic.List[string]'
        foreach ($strPath in @($objProduct.UninstallKeys)) {
            $listPath.Add($strPath)
        }
        $listPath.Add($script:strClassesInstaller + '\Products\' + $objProduct.PackedProductCode)
        $listPath.Add($script:strClassesInstaller + '\Features\' + $objProduct.PackedProductCode)
        $listPath.Add($script:strUserData + '\Products\' + $objProduct.PackedProductCode)
        foreach ($objPatch in @($objProduct.Patches)) {
            $listPath.Add($script:strClassesInstaller + '\Patches\' + $objPatch.PackedPatchCode)
            $listPath.Add($script:strUserData + '\Patches\' + $objPatch.PackedPatchCode)
        }
        foreach ($strPath in $listPath) {
            foreach ($objEntry in @(Export-RegistryKeyEntry -Path $strPath -Recurse)) {
                $listEntry.Add($objEntry)
            }
        }
    }
    $hashtableUpgrade = @{}
    foreach ($objUpgrade in @(Get-UpgradeCodeEntry -PackedProductCode $listPacked.ToArray())) {
        if ($null -ne $objUpgrade.Entry) {
            $listEntry.Add($objUpgrade.Entry)
        }
        foreach ($strPacked in @($objUpgrade.PackedProductCodes)) {
            $hashtableUpgrade[$strPacked] = $objUpgrade.UpgradeCode
        }
    }
    $hashsetDependencyCode = New-Object -TypeName 'System.Collections.Generic.HashSet[string]' -ArgumentList ([StringComparer]::OrdinalIgnoreCase)
    foreach ($strCode in $listProductCode) {
        [void]$hashsetDependencyCode.Add($strCode)
    }
    foreach ($objParent in $listParent) {
        [void]$hashsetDependencyCode.Add([string]$objParent.Entry.KeyName)
        foreach ($objEntry in @(Export-RegistryKeyEntry -Path ([string]$objParent.Entry.RegistryPath) -Recurse)) {
            $listEntry.Add($objEntry)
        }
    }
    foreach ($objProvider in $arrProvider) {
        if ($hashsetDependencyCode.Contains([string]$objProvider.Code)) {
            foreach ($objEntry in @(Export-RegistryKeyEntry -Path $objProvider.Path -Recurse)) {
                $listEntry.Add($objEntry)
            }
        }
    }
    $intComponentEntry = 0
    foreach ($objEntry in @(Get-ComponentValueEntry -PackedProductCode $listPacked.ToArray())) {
        $listEntry.Add($objEntry)
        $intComponentEntry++
    }
    Write-KitLog -Message ('  {0} registry key(s), {1} of them component keys.' -f $listEntry.Count, $intComponentEntry)

    $objFirst = $listSelected[0]
    $strKitName = Get-KitFolderName -Name ([string]$objFirst.DisplayName) -Version ([string]$objFirst.DisplayVersion)
    $strOutputRoot = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputPath)
    $strKitRoot = Join-Path -Path $strOutputRoot -ChildPath $strKitName
    if (Test-Path -LiteralPath $strKitRoot) {
        $strKitName = '{0}_{1}' -f $strKitName, (Get-Date -Format 'yyyyMMddHHmmss')
        $strKitRoot = Join-Path -Path $strOutputRoot -ChildPath $strKitName
    }
    if (-not $script:objCmdlet.ShouldProcess($strKitRoot, 'Write the repair kit')) {
        return
    }
    [void][System.IO.Directory]::CreateDirectory($strKitRoot)
    $script:strLogFile = Join-Path -Path $strKitRoot -ChildPath 'capture.log'
    Write-KitLog -Message ('Writing the kit to {0}.' -f $strKitRoot)

    $listFile = New-Object -TypeName 'System.Collections.Generic.List[pscustomobject]'
    $listManifestProduct = New-Object -TypeName 'System.Collections.Generic.List[pscustomobject]'
    foreach ($objProduct in $listProduct) {
        $objSource = $hashtableSource[$objProduct.ProductCode]
        $strPackageName = [string]$objProduct.PackageName
        if ([string]::IsNullOrEmpty($strPackageName)) {
            $strPackageName = Split-Path -Path $objSource.Path -Leaf
        }
        $strRelativeFolder = 'source\' + $objProduct.ProductCode
        $strSourceFolder = Split-Path -Path $objSource.Path -Parent
        Write-KitLog -Message ('Copying the source of {0}.' -f $objProduct.ProductName)
        if ($objSource.Layout -eq 'Folder') {
            foreach ($objRecord in @(Copy-KitFolder -SourceFolder $strSourceFolder -KitRoot $strKitRoot -RelativeFolder $strRelativeFolder -RenameFrom $objSource.Path -RenameTo $strPackageName)) {
                $listFile.Add($objRecord)
            }
        } else {
            $listFile.Add((Copy-KitFile -SourcePath $objSource.Path -KitRoot $strKitRoot -RelativePath (Join-Path -Path $strRelativeFolder -ChildPath $strPackageName)))
            foreach ($strCabinet in @($objSource.ExternalFiles)) {
                $listFile.Add((Copy-KitFile -SourcePath (Join-Path -Path $strSourceFolder -ChildPath $strCabinet) -KitRoot $strKitRoot -RelativePath (Join-Path -Path $strRelativeFolder -ChildPath $strCabinet)))
            }
        }

        # Windows Installer keeps the transforms and icons of a per-machine
        # product in %windir%\Installer\{ProductCode}. A missing transform
        # blocks a maintenance installation, so the kit keeps a copy.
        $strKitInstallerFolder = ''
        $strInstallerFolder = Join-Path -Path $env:SystemRoot -ChildPath ('Installer\' + $objProduct.ProductCode)
        if ((Test-Path -LiteralPath $strInstallerFolder -PathType Container) -and (@(Get-ChildItem -LiteralPath $strInstallerFolder -File -Recurse -ErrorAction SilentlyContinue).Count -gt 0)) {
            $strKitInstallerFolder = 'installer\' + $objProduct.ProductCode
            Write-KitLog -Message ('Copying the cached transforms and icons of {0}.' -f $objProduct.ProductName)
            foreach ($objRecord in @(Copy-KitFolder -SourceFolder $strInstallerFolder -KitRoot $strKitRoot -RelativeFolder $strKitInstallerFolder)) {
                $listFile.Add($objRecord)
            }
        }
        # A secure-at-source transform is restored from the root of the
        # package source. Put each listed transform file next to the package
        # in the kit.
        foreach ($strTransform in @(([string]$objProduct.Transforms).Split(';'))) {
            $strItem = $strTransform.Trim().TrimStart('@', '|')
            if ([string]::IsNullOrEmpty($strItem) -or $strItem.StartsWith(':')) {
                continue
            }
            $strLeaf = Split-Path -Path $strItem -Leaf
            $strKitTransform = Join-Path -Path $strRelativeFolder -ChildPath $strLeaf
            if (Test-Path -LiteralPath (Join-Path -Path $strKitRoot -ChildPath $strKitTransform) -PathType Leaf) {
                continue
            }
            $listTransformCandidate = New-Object -TypeName 'System.Collections.Generic.List[string]'
            if ([System.IO.Path]::IsPathRooted($strItem)) {
                $listTransformCandidate.Add($strItem)
            }
            $listTransformCandidate.Add((Join-Path -Path $strInstallerFolder -ChildPath $strLeaf))
            $listTransformCandidate.Add((Join-Path -Path $strSourceFolder -ChildPath $strLeaf))
            $boolCopied = $false
            foreach ($strCandidate in $listTransformCandidate) {
                if (Test-Path -LiteralPath $strCandidate -PathType Leaf) {
                    $listFile.Add((Copy-KitFile -SourcePath $strCandidate -KitRoot $strKitRoot -RelativePath $strKitTransform))
                    $boolCopied = $true
                    break
                }
            }
            if (-not $boolCopied) {
                Write-KitLog -Message ('{0}: the transform {1} was not found. A repair that needs it can fail.' -f $objProduct.ProductName, $strItem) -Level Warning
            }
        }

        $listManifestPatch = New-Object -TypeName 'System.Collections.Generic.List[pscustomobject]'
        foreach ($objPatch in @($objProduct.Patches)) {
            $objPatchSource = $hashtablePatchSource[$objPatch.PatchCode]
            $strPatchName = [string]$objPatch.PackageName
            if ([string]::IsNullOrEmpty($strPatchName)) {
                $strPatchName = Split-Path -Path $objPatchSource.Path -Leaf
            }
            $strPatchFolder = 'patches\' + $objPatch.PatchCode
            $listFile.Add((Copy-KitFile -SourcePath $objPatchSource.Path -KitRoot $strKitRoot -RelativePath (Join-Path -Path $strPatchFolder -ChildPath $strPatchName)))
            $listManifestPatch.Add([pscustomobject]@{
                    PatchCode = $objPatch.PatchCode
                    PackedPatchCode = $objPatch.PackedPatchCode
                    DisplayName = $objPatch.DisplayName
                    State = $objPatch.State
                    PackageName = $strPatchName
                    LocalPackage = $objPatch.LocalPackage
                    SourceOrigin = $objPatchSource.Origin
                    KitFolder = $strPatchFolder
                })
        }

        $strPacked = $objProduct.PackedProductCode
        $strUpgradeCode = ''
        if ($hashtableUpgrade.ContainsKey($strPacked)) {
            $strUpgradeCode = [string]$hashtableUpgrade[$strPacked]
        }
        $listManifestProduct.Add([pscustomobject]@{
                ProductCode = $objProduct.ProductCode
                PackedProductCode = $strPacked
                ProductName = $objProduct.ProductName
                Version = $objProduct.Version
                Publisher = $objProduct.Publisher
                PackageCode = $objProduct.PackageCode
                PackageName = $strPackageName
                Transforms = [string]$objProduct.Transforms
                KitInstallerFolder = $strKitInstallerFolder
                UpgradeCode = $strUpgradeCode
                InstallLocation = $objProduct.InstallLocation
                UninstallKeys = @($objProduct.UninstallKeys)
                SourceOrigin = $objSource.Origin
                SourceLayout = $objSource.Layout
                OriginalSourceFolder = Get-NormalizedFolder -Path $strSourceFolder
                KitFolder = $strRelativeFolder
                Patches = $listManifestPatch.ToArray()
            })
    }

    $listManifestParent = New-Object -TypeName 'System.Collections.Generic.List[pscustomobject]'
    foreach ($objParent in $listParent) {
        $objEntry = $objParent.Entry
        $strKitBundleFolder = ''
        if (($objEntry.Type -eq 'Bundle') -and (-not [string]::IsNullOrEmpty([string]$objEntry.BundleCachePath))) {
            if (Test-Path -LiteralPath $objEntry.BundleCachePath -PathType Leaf) {
                $strKitBundleFolder = 'bundle\' + $objEntry.KeyName
                foreach ($objRecord in @(Copy-KitFolder -SourceFolder (Split-Path -Path $objEntry.BundleCachePath -Parent) -KitRoot $strKitRoot -RelativeFolder $strKitBundleFolder)) {
                    $listFile.Add($objRecord)
                }
            } else {
                Write-KitLog -Message ('The cached bundle {0} does not exist. Repair-Remove.ps1 uses msiexec for this bundle.' -f $objEntry.BundleCachePath) -Level Warning
            }
        }
        $listManifestParent.Add([pscustomobject]@{
                Type = $objEntry.Type
                KeyName = $objEntry.KeyName
                RegistryPath = $objEntry.RegistryPath
                DisplayName = $objEntry.DisplayName
                DisplayVersion = $objEntry.DisplayVersion
                Publisher = $objEntry.Publisher
                BundleCachePath = $objEntry.BundleCachePath
                KitBundleFolder = $strKitBundleFolder
                UninstallString = $objEntry.UninstallString
                QuietUninstallString = $objEntry.QuietUninstallString
                ProductCodes = @($objParent.ProductCodes)
            })
    }

    Write-KitJson -InputObject ([pscustomobject]@{ SchemaVersion = $script:intSchemaVersion; Entries = $listEntry.ToArray() }) -Path (Join-Path -Path $strKitRoot -ChildPath 'registry.json')
    $objManifest = [pscustomobject]@{
        SchemaVersion = $script:intSchemaVersion
        KitName = $strKitName
        CaptureDate = (Get-Date).ToString('o')
        OSVersion = [Environment]::OSVersion.Version.ToString()
        Is64BitOperatingSystem = [Environment]::Is64BitOperatingSystem
        Parents = $listManifestParent.ToArray()
        Products = $listManifestProduct.ToArray()
        Files = $listFile.ToArray()
    }
    Write-KitJson -InputObject $objManifest -Path (Join-Path -Path $strKitRoot -ChildPath 'manifest.json')

    [System.IO.File]::Copy($PSCommandPath, (Join-Path -Path $strKitRoot -ChildPath 'Invoke-MsiRepairKit.ps1'), $true)
    Write-KitRepairScript -KitRoot $strKitRoot -KitName $strKitName

    Write-KitLog -Message ('The kit is ready: {0}' -f $strKitRoot)
    $script:strLogFile = $null
    return $strKitRoot
}


function Write-KitRepairScript {
    # .SYNOPSIS
    # Writes Repair-Install.ps1, Repair-Remove.ps1 and README.txt into a kit.
    #
    # .DESCRIPTION
    # Each repair script calls the copy of Invoke-MsiRepairKit.ps1 in the kit
    # folder with its action and passes its own parameters.
    #
    # .PARAMETER KitRoot
    # The kit folder.
    #
    # .PARAMETER KitName
    # The kit folder name.
    #
    # .EXAMPLE
    # Write-KitRepairScript -KitRoot $strKitRoot -KitName $strKitName
    #
    # .INPUTS
    # None.
    #
    # .OUTPUTS
    # None.
    #
    # .NOTES
    # This function is private to this script; its contract is internal.
    # Version: 1.0.20261213.0
    [CmdletBinding()]
    [OutputType([void])]
    param (
        [Parameter(Mandatory = $true)]
        [string]$KitRoot,

        [Parameter(Mandatory = $true)]
        [string]$KitName
    )

    $strTemplate = @'
# .SYNOPSIS
# __SYNOPSIS__
#
# .DESCRIPTION
# Runs Invoke-MsiRepairKit.ps1 from this folder in repair mode with the
# action __ACTION__. The script checks the product versions and the patch
# level against the kit and stops when one is different.
#
# .PARAMETER AllowMissingRegistration
# Continue when no registry data of the products exists on this computer.
#
# .EXAMPLE
# .\__FILE__
#
# .EXAMPLE
# .\__FILE__ -WhatIf
# # Shows the steps and changes nothing.
#
# .INPUTS
# None. You cannot pipe objects to this script.
#
# .OUTPUTS
# [System.Management.Automation.PSCustomObject] One object for each step.
# The exit code is 0 for success, 3010 when a restart is required, and 1
# for a failure.
#
# .NOTES
# Kit: __KIT__
# Version: 1.0.20261213.0

#Requires -Version 5.1
#Requires -RunAsAdministrator

[CmdletBinding(SupportsShouldProcess = $true)]
param (
    [switch]$AllowMissingRegistration
)

$strEngine = Join-Path -Path $PSScriptRoot -ChildPath 'Invoke-MsiRepairKit.ps1'
& $strEngine -Repair -KitPath $PSScriptRoot -Action '__ACTION__' @PSBoundParameters
exit $LASTEXITCODE
'@

    $objEncoding = New-Object -TypeName 'System.Text.UTF8Encoding' -ArgumentList $false
    foreach ($objScript in @(
            [pscustomobject]@{ File = 'Repair-Install.ps1'; Action = 'Install'; Synopsis = 'Repairs the application from this kit and keeps it installed.' },
            [pscustomobject]@{ File = 'Repair-Remove.ps1'; Action = 'Remove'; Synopsis = 'Repairs the application from this kit and then uninstalls it.' }
        )) {
        $strText = $strTemplate.Replace('__SYNOPSIS__', $objScript.Synopsis).Replace('__ACTION__', $objScript.Action).Replace('__FILE__', $objScript.File).Replace('__KIT__', $KitName)
        [System.IO.File]::WriteAllText((Join-Path -Path $KitRoot -ChildPath $objScript.File), $strText, $objEncoding)
    }

    $strReadme = @'
__KIT__

This folder repairs one Windows Installer application on a computer where its
install is broken (missing cache or source files, missing or damaged
Windows Installer registry data).

Run in an elevated 64-bit PowerShell session on the broken computer:

  Repair-Install.ps1   Repairs the application and keeps it installed.
  Repair-Remove.ps1    Repairs the application and then uninstalls it.

Add -WhatIf to see the steps without a change.

The scripts stop when the installed version or patch level is not the one in
manifest.json. Before a change, they save the current registry data to
registry-backup.json in the run folder. The run folder is under logs\ in this
folder, or under %ProgramData%\MsiRepairKit\ when this folder is read-only.
Invoke-MsiRepairKit.ps1 -RestoreBackupPath <file> writes a backup back.

Files:
  manifest.json      Products, patches, versions, sources, file hashes.
  registry.json      Known-good Windows Installer registry data.
  source\            Full MSI packages, one folder for each product code.
  patches\           MSP packages, one folder for each patch code.
  bundle\            Cached bundle programs, when the application has one.
'@
    [System.IO.File]::WriteAllText((Join-Path -Path $KitRoot -ChildPath 'README.txt'), $strReadme.Replace('__KIT__', $KitName), $objEncoding)
}
#endregion Capture


#region Repair
function Get-TargetProductState {
    # .SYNOPSIS
    # Reads the state of a kit product on this computer.
    #
    # .DESCRIPTION
    # Returns which registration keys exist, the installed version, the
    # registered patch codes and the install folder.
    #
    # .PARAMETER Product
    # A product of the manifest.
    #
    # .EXAMPLE
    # $objState = Get-TargetProductState -Product $objProduct
    #
    # .INPUTS
    # None.
    #
    # .OUTPUTS
    # [System.Management.Automation.PSCustomObject] Registered, Installed,
    # Version, PatchCodes ($null when no patch data exists) and
    # InstallLocation.
    #
    # .NOTES
    # This function is private to this script; its contract is internal.
    # Version: 1.0.20261213.0
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param (
        [Parameter(Mandatory = $true)]
        [pscustomobject]$Product
    )

    $strPacked = [string]$Product.PackedProductCode
    $strClassesProduct = $script:strClassesInstaller + '\Products\' + $strPacked
    $strUserDataProduct = $script:strUserData + '\Products\' + $strPacked
    $strProps = $strUserDataProduct + '\InstallProperties'
    $listUninstall = New-Object -TypeName 'System.Collections.Generic.List[string]'
    foreach ($strRoot in @($script:strUninstall64, $script:strUninstall32)) {
        $strPath = $strRoot + '\' + [string]$Product.ProductCode
        if (Test-RegistryKey -Path $strPath) {
            $listUninstall.Add($strPath)
        }
    }
    $boolClasses = Test-RegistryKey -Path $strClassesProduct
    $boolUserData = Test-RegistryKey -Path $strUserDataProduct

    $strVersion = [string](Get-RegistryValueData -Path $strProps -Name 'DisplayVersion')
    if ([string]::IsNullOrEmpty($strVersion) -and ($listUninstall.Count -gt 0)) {
        $strVersion = [string](Get-RegistryValueData -Path $listUninstall[0] -Name 'DisplayVersion')
    }
    if ([string]::IsNullOrEmpty($strVersion)) {
        $objVersion = Get-RegistryValueData -Path $strClassesProduct -Name 'Version'
        if ($null -ne $objVersion) {
            $intVersion = [BitConverter]::ToUInt32([BitConverter]::GetBytes([int32]$objVersion), 0)
            $strVersion = '{0}.{1}.{2}' -f (($intVersion -shr 24) -band 0xFF), (($intVersion -shr 16) -band 0xFF), ($intVersion -band 0xFFFF)
        }
    }

    $objPatchCodes = $null
    if (Test-RegistryKey -Path ($strUserDataProduct + '\Patches')) {
        $listCode = New-Object -TypeName 'System.Collections.Generic.List[string]'
        foreach ($strPackedPatch in @(Get-RegistrySubKeyName -Path ($strUserDataProduct + '\Patches'))) {
            $strPatchCode = ConvertFrom-PackedGuid -PackedGuid $strPackedPatch
            if (-not [string]::IsNullOrEmpty($strPatchCode)) {
                $listCode.Add($strPatchCode)
            }
        }
        $objPatchCodes = $listCode.ToArray()
    } else {
        $objPatchValue = Get-RegistryValueData -Path ($strClassesProduct + '\Patches') -Name 'Patches'
        if ($null -ne $objPatchValue) {
            $listCode = New-Object -TypeName 'System.Collections.Generic.List[string]'
            foreach ($strPackedPatch in @($objPatchValue)) {
                $strPatchCode = ConvertFrom-PackedGuid -PackedGuid ([string]$strPackedPatch)
                if (-not [string]::IsNullOrEmpty($strPatchCode)) {
                    $listCode.Add($strPatchCode)
                }
            }
            $objPatchCodes = $listCode.ToArray()
        }
    }

    $strInstallLocation = [string](Get-RegistryValueData -Path $strProps -Name 'InstallLocation')
    if ([string]::IsNullOrEmpty($strInstallLocation) -and ($listUninstall.Count -gt 0)) {
        $strInstallLocation = [string](Get-RegistryValueData -Path $listUninstall[0] -Name 'InstallLocation')
    }

    return [pscustomobject]@{
        Registered = ($boolClasses -or $boolUserData -or ($listUninstall.Count -gt 0))
        Installed = $boolClasses
        Version = $strVersion
        PatchCodes = $objPatchCodes
        InstallLocation = Get-NormalizedFolder -Path $strInstallLocation
    }
}


function Test-VersionEqual {
    # .SYNOPSIS
    # Compares two version strings.
    #
    # .DESCRIPTION
    # Compares as System.Version when both parse, with missing parts treated
    # as 0. Else compares the text, case-insensitive.
    #
    # .PARAMETER ReferenceVersion
    # The first version.
    #
    # .PARAMETER DifferenceVersion
    # The second version.
    #
    # .EXAMPLE
    # Test-VersionEqual -ReferenceVersion '14.40.33810' -DifferenceVersion '14.40.33810.0'
    # # Returns $true.
    #
    # .INPUTS
    # None.
    #
    # .OUTPUTS
    # [System.Boolean] $true when the versions are equal, else $false.
    #
    # .NOTES
    # This function is private to this script; its contract is internal.
    # Version: 1.0.20261213.0
    [CmdletBinding()]
    [OutputType([bool])]
    param (
        [AllowEmptyString()]
        [string]$ReferenceVersion,

        [AllowEmptyString()]
        [string]$DifferenceVersion
    )

    $objReference = $null
    $objDifference = $null
    if ([version]::TryParse($ReferenceVersion, [ref]$objReference) -and [version]::TryParse($DifferenceVersion, [ref]$objDifference)) {
        $arrReference = @($objReference.Major, $objReference.Minor, [Math]::Max($objReference.Build, 0), [Math]::Max($objReference.Revision, 0))
        $arrDifference = @($objDifference.Major, $objDifference.Minor, [Math]::Max($objDifference.Build, 0), [Math]::Max($objDifference.Revision, 0))
        for ($intIndex = 0; $intIndex -lt 4; $intIndex++) {
            if ($arrReference[$intIndex] -ne $arrDifference[$intIndex]) {
                return $false
            }
        }
        return $true
    }
    return ([string]::Equals($ReferenceVersion, $DifferenceVersion, [StringComparison]::OrdinalIgnoreCase))
}


function Get-KitWorkFolder {
    # .SYNOPSIS
    # Creates the run folder for logs and the registry backup.
    #
    # .DESCRIPTION
    # Uses logs\<time stamp> in the kit folder when the kit folder is
    # writable, else %ProgramData%\MsiRepairKit\<kit name>\<time stamp>.
    #
    # .PARAMETER KitRoot
    # The kit folder.
    #
    # .PARAMETER KitName
    # The kit name.
    #
    # .EXAMPLE
    # $strRunFolder = Get-KitWorkFolder -KitRoot $strKitRoot -KitName $strKitName
    #
    # .INPUTS
    # None.
    #
    # .OUTPUTS
    # [System.String] The run folder.
    #
    # .NOTES
    # This function is private to this script; its contract is internal.
    # Version: 1.0.20261213.0
    [CmdletBinding()]
    [OutputType([string])]
    param (
        [Parameter(Mandatory = $true)]
        [string]$KitRoot,

        [Parameter(Mandatory = $true)]
        [string]$KitName
    )

    $strStamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $strCandidate = Join-Path -Path (Join-Path -Path $KitRoot -ChildPath 'logs') -ChildPath $strStamp
    try {
        [void][System.IO.Directory]::CreateDirectory($strCandidate)
        $strProbe = Join-Path -Path $strCandidate -ChildPath 'write.test'
        [System.IO.File]::WriteAllText($strProbe, 'test')
        [System.IO.File]::Delete($strProbe)
        return $strCandidate
    } catch {
        Write-Debug -Message ('The kit folder is not writable: {0}' -f $_.Exception.Message)
    }
    $strFallback = Join-Path -Path (Join-Path -Path (Join-Path -Path $env:ProgramData -ChildPath 'MsiRepairKit') -ChildPath $KitName) -ChildPath $strStamp
    [void][System.IO.Directory]::CreateDirectory($strFallback)
    return $strFallback
}


function Test-KitLocalValueKept {
    # .SYNOPSIS
    # Tests if repair keeps a registry value of this computer in place of the
    # captured value.
    #
    # .DESCRIPTION
    # A value of a product or patch source list is kept when it exists,
    # because it names the sources of this computer. A LocalPackage value of
    # UserData is kept when the file that it names exists, because it is the
    # cached package of this computer. Every other value is not kept.
    #
    # .PARAMETER Path
    # The key path under HKEY_LOCAL_MACHINE.
    #
    # .PARAMETER Name
    # The value name.
    #
    # .PARAMETER ExistingValue
    # The value data on this computer, or $null when the value does not exist.
    #
    # .EXAMPLE
    # Test-KitLocalValueKept -Path $strPath -Name 'LocalPackage' -ExistingValue 'C:\Windows\Installer\1a2b.msi'
    # # Returns $true when the path is a UserData key and the file exists.
    #
    # .INPUTS
    # None.
    #
    # .OUTPUTS
    # [System.Boolean] $true when the value is kept, else $false.
    #
    # .NOTES
    # This function is private to this script; its contract is internal.
    # Version: 1.0.20261214.0
    [CmdletBinding()]
    [OutputType([bool])]
    param (
        [Parameter(Mandatory = $true)]
        [string]$Path,

        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$Name,

        [AllowNull()]
        [object]$ExistingValue
    )

    if ($null -eq $ExistingValue) {
        return $false
    }
    if ($Path -match '\\Classes\\Installer\\(Products|Patches)\\[0-9A-F]{32}\\SourceList(\\|$)') {
        return $true
    }
    if (($Name -eq 'LocalPackage') -and ($Path -match '\\Installer\\UserData\\S-1-5-18\\(Products\\[0-9A-F]{32}\\InstallProperties|Patches\\[0-9A-F]{32})$')) {
        $strFile = [Environment]::ExpandEnvironmentVariables([string]$ExistingValue)
        return ((-not [string]::IsNullOrWhiteSpace($strFile)) -and (Test-Path -LiteralPath $strFile -PathType Leaf))
    }
    return $false
}


function Invoke-ProcessStep {
    # .SYNOPSIS
    # Starts a program, waits for it and returns a step record.
    #
    # .DESCRIPTION
    # Runs the program with no new window. Exit codes 0, 1641 and 3010 are
    # success.
    #
    # .PARAMETER FilePath
    # The program.
    #
    # .PARAMETER ArgumentText
    # The command line arguments as one string.
    #
    # .PARAMETER Step
    # The step name for the record.
    #
    # .PARAMETER Code
    # The product code or key name for the record.
    #
    # .PARAMETER Name
    # The product name for the record.
    #
    # .PARAMETER LogPath
    # The log file of the step.
    #
    # .EXAMPLE
    # Invoke-ProcessStep -FilePath $strMsiexec -ArgumentText '/fvomus {X} /qn' -Step 'Repair' -Code '{X}' -Name 'App' -LogPath $strLog
    #
    # .INPUTS
    # None.
    #
    # .OUTPUTS
    # [System.Management.Automation.PSCustomObject] Step, Code, Name,
    # ExitCode, Result and LogPath. ExitCode is -1 when the step did not run.
    #
    # .NOTES
    # This function is private to this script; its contract is internal.
    # Version: 1.0.20261213.0
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param (
        [Parameter(Mandatory = $true)]
        [string]$FilePath,

        [Parameter(Mandatory = $true)]
        [string]$ArgumentText,

        [Parameter(Mandatory = $true)]
        [string]$Step,

        [Parameter(Mandatory = $true)]
        [string]$Code,

        [AllowEmptyString()]
        [string]$Name = '',

        [AllowEmptyString()]
        [string]$LogPath = ''
    )

    $strTarget = '{0} {1}' -f $FilePath, $ArgumentText
    if (-not $script:objCmdlet.ShouldProcess($strTarget, $Step)) {
        return [pscustomobject]@{ Step = $Step; Code = $Code; Name = $Name; ExitCode = -1; Result = 'Skipped'; LogPath = $LogPath }
    }
    Write-KitLog -Message ('{0} {1}: {2}' -f $Step, $Name, $strTarget)
    $objProcess = Start-Process -FilePath $FilePath -ArgumentList $ArgumentText -Wait -PassThru -NoNewWindow
    $intExit = [int]$objProcess.ExitCode
    $strResult = 'Failed'
    if ($script:arrSuccessExitCode -contains $intExit) {
        $strResult = 'Succeeded'
        if ($script:arrRestartExitCode -contains $intExit) {
            $strResult = 'RestartRequired'
        }
    }
    Write-KitLog -Message ('  exit code {0} ({1})' -f $intExit, $strResult)
    return [pscustomobject]@{ Step = $Step; Code = $Code; Name = $Name; ExitCode = $intExit; Result = $strResult; LogPath = $LogPath }
}


function Add-KitSourceListEntry {
    # .SYNOPSIS
    # Registers a kit folder as the first network source of a product or
    # patch.
    #
    # .DESCRIPTION
    # Uses the Product object or the Patch object of the Windows Installer
    # automation interface in the machine context:
    # Installer.Product(ProductCode, '', 4) or
    # Installer.Patch(PatchCode, ProductCode, '', 4). Calls
    # SourceListAddSource with the network type and index 1, then sets
    # SourceListInfo('LastUsedSource') to 'n;' and the folder, because the
    # installer checks the last used source first. When the registered
    # package name differs from the file in the kit, also sets
    # SourceListInfo('PackageName'). The function does not write the source
    # list keys in the registry. When the automation interface fails, it
    # logs the error and returns $false.
    #
    # .PARAMETER ProductCode
    # The product code.
    #
    # .PARAMETER PatchCode
    # The patch code, or an empty string for the product source list.
    #
    # .PARAMETER Folder
    # The folder to add.
    #
    # .PARAMETER PackageName
    # The file name of the package in the folder, or an empty string.
    #
    # .EXAMPLE
    # Add-KitSourceListEntry -ProductCode '{X}' -PatchCode '' -Folder 'D:\Kit\source\{X}\' -PackageName 'a.msi'
    #
    # .INPUTS
    # None.
    #
    # .OUTPUTS
    # [System.Boolean] $true when the source list has the folder, or when
    # WhatIf skipped the change. $false when the change failed.
    #
    # .NOTES
    # This function is private to this script; its contract is internal.
    # Version: 1.0.20261214.0
    [CmdletBinding()]
    [OutputType([bool])]
    param (
        [Parameter(Mandatory = $true)]
        [string]$ProductCode,

        [AllowEmptyString()]
        [string]$PatchCode = '',

        [Parameter(Mandatory = $true)]
        [string]$Folder,

        [AllowEmptyString()]
        [string]$PackageName = ''
    )

    $strFolder = Get-NormalizedFolder -Path $Folder
    $strTarget = $ProductCode
    if (-not [string]::IsNullOrEmpty($PatchCode)) {
        $strTarget = $PatchCode
    }
    if (-not $script:objCmdlet.ShouldProcess($strTarget, ('Add the source {0} and make it the last used source' -f $strFolder))) {
        return $true
    }
    $objInstaller = $null
    $objItem = $null
    try {
        $objInstaller = New-Object -ComObject 'WindowsInstaller.Installer'
        if ([string]::IsNullOrEmpty($PatchCode)) {
            # An empty user SID names the machine context. A null or DBNull argument
            # fails with a type mismatch.
            $objItem = Invoke-ComMember -ComObject $objInstaller -Name 'Product' -MemberType 'GetProperty' -ArgumentList @($ProductCode, '', $script:intContextMachine)
        } else {
            $objItem = Invoke-ComMember -ComObject $objInstaller -Name 'Patch' -MemberType 'GetProperty' -ArgumentList @($PatchCode, $ProductCode, '', $script:intContextMachine)
        }
        if ($null -eq $objItem) {
            throw ('Windows Installer returned no object for {0}.' -f $strTarget)
        }
        [void](Invoke-ComMember -ComObject $objItem -Name 'SourceListAddSource' -MemberType 'InvokeMethod' -ArgumentList @($script:intSourceTypeNetwork, $strFolder, 1))
        if (-not [string]::IsNullOrEmpty($PackageName)) {
            $strRegistered = [string](Invoke-ComMember -ComObject $objItem -Name 'SourceListInfo' -MemberType 'GetProperty' -ArgumentList @('PackageName'))
            if (-not [string]::Equals($strRegistered, $PackageName, [StringComparison]::OrdinalIgnoreCase)) {
                [void](Invoke-ComMember -ComObject $objItem -Name 'SourceListInfo' -MemberType 'SetProperty' -ArgumentList @('PackageName', $PackageName))
                Write-KitLog -Message ('Source list of {0}: package name {1} (was {2})' -f $strTarget, $PackageName, $strRegistered)
            }
        }
        [void](Invoke-ComMember -ComObject $objItem -Name 'SourceListInfo' -MemberType 'SetProperty' -ArgumentList @('LastUsedSource', ('n;' + $strFolder)))
        $strLastUsed = [string](Invoke-ComMember -ComObject $objItem -Name 'SourceListInfo' -MemberType 'GetProperty' -ArgumentList @('LastUsedSource'))
        Write-KitLog -Message ('Source list of {0}: added {1}; last used source is now {2}' -f $strTarget, $strFolder, $strLastUsed)
        return $true
    } catch {
        Write-Debug -Message ('Add-KitSourceListEntry: {0}' -f $_.Exception.Message)
        $strMessage = $_.Exception.Message
        if ($null -ne $_.Exception.InnerException) {
            $strMessage = $_.Exception.InnerException.Message
        }
        Write-KitLog -Message ('Windows Installer could not add the source of {0}: {1}' -f $strTarget, $strMessage) -Level Warning
        return $false
    } finally {
        Remove-ComReference -ComObject @($objItem, $objInstaller)
    }
}


function Restore-KitFile {
    # .SYNOPSIS
    # Copies kit files back to a folder where they are missing.
    #
    # .DESCRIPTION
    # Copies each file of a kit folder to the target folder when the target
    # file does not exist.
    #
    # .PARAMETER KitFolder
    # The full path of the kit folder.
    #
    # .PARAMETER TargetFolder
    # The folder to restore into.
    #
    # .EXAMPLE
    # Restore-KitFile -KitFolder 'D:\Kit\source\{X}' -TargetFolder 'C:\ProgramData\Package Cache\{X}v1\'
    #
    # .INPUTS
    # None.
    #
    # .OUTPUTS
    # None.
    #
    # .NOTES
    # This function is private to this script; its contract is internal.
    # Version: 1.0.20261213.0
    [CmdletBinding()]
    [OutputType([void])]
    param (
        [Parameter(Mandatory = $true)]
        [string]$KitFolder,

        [Parameter(Mandatory = $true)]
        [string]$TargetFolder
    )

    $strKitFolder = Get-NormalizedFolder -Path $KitFolder
    $strTargetFolder = Get-NormalizedFolder -Path $TargetFolder
    foreach ($objFile in @(Get-ChildItem -LiteralPath $strKitFolder -File -Recurse)) {
        $strTarget = $strTargetFolder + $objFile.FullName.Substring($strKitFolder.Length)
        if (Test-Path -LiteralPath $strTarget -PathType Leaf) {
            continue
        }
        if ($script:objCmdlet.ShouldProcess($strTarget, 'Restore the missing file')) {
            [void][System.IO.Directory]::CreateDirectory((Split-Path -Path $strTarget -Parent))
            [System.IO.File]::Copy($objFile.FullName, $strTarget, $false)
            Write-KitLog -Message ('Restored {0}' -f $strTarget)
        }
    }
}


function Invoke-MsiRepairKitAction {
    # .SYNOPSIS
    # Repairs, and for the Remove action uninstalls, the application of a
    # kit.
    #
    # .DESCRIPTION
    # 1. Checks the kit files against their hashes.
    # 2. Checks the version and patch level of each product, and other
    #    products with the same upgrade code. Stops when one is different.
    # 3. Saves the current registry data of the kit keys and values.
    # 4. Writes the known-good registry data. Install folders are changed to
    #    the local folder. Component values that exist with another path,
    #    source list values that exist and a LocalPackage whose file exists
    #    are not changed.
    #    With WhatIf, steps 3 and 4 change nothing, no run folder is made and
    #    the messages go to the console only.
    # 5. Restores missing package cache files, cached patches and cached
    #    bundle programs.
    # 6. Adds the kit folders to the source lists.
    # 7. Runs msiexec /fvomus for each product.
    # 8. For Remove: runs the bundle or setup uninstaller, then msiexec /x
    #    for each product that is still installed, then removes parent
    #    entries that have no installed product left.
    #
    # .PARAMETER KitPath
    # The kit folder.
    #
    # .PARAMETER Action
    # Install or Remove.
    #
    # .PARAMETER AllowMissingRegistration
    # Continue when no registration of the products exists.
    #
    # .EXAMPLE
    # Invoke-MsiRepairKitAction -KitPath 'D:\Kit' -Action 'Install'
    #
    # .INPUTS
    # None.
    #
    # .OUTPUTS
    # [System.Management.Automation.PSCustomObject] One record for each
    # process step. Sets $script:intExitCode.
    #
    # .NOTES
    # This function is private to this script; its contract is internal.
    # Version: 1.0.20261214.0
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param (
        [Parameter(Mandatory = $true)]
        [string]$KitPath,

        [Parameter(Mandatory = $true)]
        [ValidateSet('Install', 'Remove')]
        [string]$Action,

        [switch]$AllowMissingRegistration
    )

    $strKitRoot = Get-NormalizedFolder -Path $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($KitPath)
    $strManifestPath = Join-Path -Path $strKitRoot -ChildPath 'manifest.json'
    $strRegistryPath = Join-Path -Path $strKitRoot -ChildPath 'registry.json'
    if ((-not (Test-Path -LiteralPath $strManifestPath -PathType Leaf)) -or (-not (Test-Path -LiteralPath $strRegistryPath -PathType Leaf))) {
        throw ('{0} is not a repair kit folder: manifest.json or registry.json is missing.' -f $strKitRoot)
    }
    $objManifest = Read-KitJson -Path $strManifestPath
    if ([int]$objManifest.SchemaVersion -ne $script:intSchemaVersion) {
        throw ('The kit has schema version {0}. This script reads version {1}.' -f $objManifest.SchemaVersion, $script:intSchemaVersion)
    }
    if ([bool]$objManifest.Is64BitOperatingSystem -ne [Environment]::Is64BitOperatingSystem) {
        throw 'The kit was captured on Windows with another bitness. Use a kit from Windows with the same bitness.'
    }
    $arrEntry = @((Read-KitJson -Path $strRegistryPath).Entries)
    $arrProduct = @($objManifest.Products)
    $arrParent = @($objManifest.Parents)

    if ($WhatIfPreference) {
        # The path only appears in the WhatIf messages. No folder is made and
        # no log file is set.
        $strRunFolder = Join-Path -Path (Join-Path -Path $strKitRoot -ChildPath 'logs') -ChildPath (Get-Date -Format 'yyyyMMdd-HHmmss')
        Write-KitLog -Message ('Kit {0}, action {1}. WhatIf: no run folder, log or registry backup is made.' -f $objManifest.KitName, $Action)
    } else {
        $strRunFolder = Get-KitWorkFolder -KitRoot $strKitRoot -KitName ([string]$objManifest.KitName)
        $script:strLogFile = Join-Path -Path $strRunFolder -ChildPath 'repair.log'
        Write-KitLog -Message ('Kit {0}, action {1}. Run folder: {2}' -f $objManifest.KitName, $Action, $strRunFolder)
    }

    Write-KitLog -Message 'Checking the kit files.'
    $listProblem = New-Object -TypeName 'System.Collections.Generic.List[string]'
    foreach ($objFile in @($objManifest.Files)) {
        $strFile = Join-Path -Path $strKitRoot -ChildPath ([string]$objFile.RelativePath)
        if (-not (Test-Path -LiteralPath $strFile -PathType Leaf)) {
            $listProblem.Add(('The kit file {0} is missing.' -f $objFile.RelativePath))
        } elseif ((Get-KitFileHash -Path $strFile) -ne [string]$objFile.Sha256) {
            $listProblem.Add(('The kit file {0} is changed (hash mismatch).' -f $objFile.RelativePath))
        }
    }

    Write-KitLog -Message 'Checking the versions and the patch level.'
    $hashtableState = @{}
    $boolAnyRegistered = $false
    $hashsetKitProduct = New-Object -TypeName 'System.Collections.Generic.HashSet[string]' -ArgumentList ([StringComparer]::OrdinalIgnoreCase)
    foreach ($objProduct in $arrProduct) {
        [void]$hashsetKitProduct.Add([string]$objProduct.ProductCode)
    }
    foreach ($objProduct in $arrProduct) {
        $objState = Get-TargetProductState -Product $objProduct
        $hashtableState[[string]$objProduct.ProductCode] = $objState
        if ($objState.Registered) {
            $boolAnyRegistered = $true
            if ((-not [string]::IsNullOrEmpty($objState.Version)) -and (-not (Test-VersionEqual -ReferenceVersion ([string]$objProduct.Version) -DifferenceVersion $objState.Version))) {
                $listProblem.Add(('{0}: version {1} is installed; the kit has version {2}.' -f $objProduct.ProductName, $objState.Version, $objProduct.Version))
            }
            if ($null -ne $objState.PatchCodes) {
                $arrKitPatch = @(@($objProduct.Patches) | ForEach-Object { [string]$_.PatchCode } | Sort-Object)
                $arrTargetPatch = @(@($objState.PatchCodes) | Sort-Object)
                if (($arrKitPatch -join ';') -ne ($arrTargetPatch -join ';')) {
                    $listProblem.Add(('{0}: the installed patches ({1}) are not the patches of the kit ({2}).' -f $objProduct.ProductName, ($arrTargetPatch -join ', '), ($arrKitPatch -join ', ')))
                }
            } elseif (@($objProduct.Patches).Count -gt 0) {
                Write-KitLog -Message ('{0}: no patch data exists on this computer. The patch data of the kit is used.' -f $objProduct.ProductName) -Level Warning
            }
        }
        if (-not [string]::IsNullOrEmpty([string]$objProduct.UpgradeCode)) {
            $strUpgradePath = $script:strClassesInstaller + '\UpgradeCodes\' + (ConvertTo-PackedGuid -Guid ([string]$objProduct.UpgradeCode))
            $objUpgradeKey = $script:objHklm.OpenSubKey($strUpgradePath, $false)
            if ($null -ne $objUpgradeKey) {
                try {
                    foreach ($strValueName in $objUpgradeKey.GetValueNames()) {
                        $strRelated = ConvertFrom-PackedGuid -PackedGuid $strValueName
                        if ((-not [string]::IsNullOrEmpty($strRelated)) -and (-not $hashsetKitProduct.Contains($strRelated)) -and (Test-RegistryKey -Path ($script:strClassesInstaller + '\Products\' + $strValueName))) {
                            $strRelatedName = [string](Get-RegistryValueData -Path ($script:strClassesInstaller + '\Products\' + $strValueName) -Name 'ProductName')
                            $listProblem.Add(('{0} ({1}) is installed with the upgrade code of {2}. The kit is for {2} {3}.' -f $strRelatedName, $strRelated, $objProduct.ProductName, $objProduct.Version))
                        }
                    }
                } finally {
                    $objUpgradeKey.Close()
                }
            }
        }
    }
    foreach ($objParent in $arrParent) {
        $strParentVersion = [string](Get-RegistryValueData -Path ([string]$objParent.RegistryPath) -Name 'DisplayVersion')
        if ((-not [string]::IsNullOrEmpty($strParentVersion)) -and (-not (Test-VersionEqual -ReferenceVersion ([string]$objParent.DisplayVersion) -DifferenceVersion $strParentVersion))) {
            $listProblem.Add(('{0}: version {1} is installed; the kit has version {2}.' -f $objParent.DisplayName, $strParentVersion, $objParent.DisplayVersion))
        }
        if (-not [string]::IsNullOrEmpty($strParentVersion)) {
            $boolAnyRegistered = $true
        }
    }
    if ((-not $boolAnyRegistered) -and (-not $AllowMissingRegistration.IsPresent)) {
        $listProblem.Add('No registry data of the application exists on this computer. The application may not be installed. Use -AllowMissingRegistration to continue.')
    }
    if ($listProblem.Count -gt 0) {
        foreach ($strProblem in $listProblem) {
            Write-KitLog -Message $strProblem -Level Warning
        }
        $script:intExitCode = 1
        $strWhere = 'listed above'
        if ($null -ne $script:strLogFile) {
            $strWhere = 'listed above and in {0}' -f $script:strLogFile
        }
        throw ('The repair stopped before a change. {0} problem(s), {1}.' -f $listProblem.Count, $strWhere)
    }

    if (-not $WhatIfPreference) {
        $strBackupPath = Join-Path -Path $strRunFolder -ChildPath 'registry-backup.json'
        Write-KitLog -Message ('Saving the current registry data to {0}.' -f $strBackupPath)
        $listBackup = New-Object -TypeName 'System.Collections.Generic.List[pscustomobject]'
        foreach ($objEntry in $arrEntry) {
            if ([string]$objEntry.Scope -eq 'Key') {
                foreach ($objCurrent in @(Export-RegistryKeyEntry -Path ([string]$objEntry.Path))) {
                    $listBackup.Add($objCurrent)
                }
            } else {
                $arrName = @(@($objEntry.Values) | ForEach-Object { [string]$_.Name })
                foreach ($objCurrent in @(Export-RegistryValueEntry -Path ([string]$objEntry.Path) -ValueName $arrName)) {
                    $listBackup.Add($objCurrent)
                }
            }
        }
        Write-KitJson -InputObject ([pscustomobject]@{ SchemaVersion = $script:intSchemaVersion; Entries = $listBackup.ToArray() }) -Path $strBackupPath
    }

    $listPrefix = New-Object -TypeName 'System.Collections.Generic.List[pscustomobject]'
    foreach ($objProduct in $arrProduct) {
        $strOld = [string]$objProduct.InstallLocation
        $strNew = [string]$hashtableState[[string]$objProduct.ProductCode].InstallLocation
        if ((-not [string]::IsNullOrEmpty($strOld)) -and (-not [string]::IsNullOrEmpty($strNew)) -and (-not [string]::Equals($strOld, $strNew, [StringComparison]::OrdinalIgnoreCase))) {
            Write-KitLog -Message ('{0}: install folder {1} on this computer; the kit has {2}. Paths are changed to the local folder.' -f $objProduct.ProductName, $strNew, $strOld) -Level Warning
            $listPrefix.Add([pscustomobject]@{ OldPrefix = $strOld; NewPrefix = $strNew })
        }
    }
    $arrPrefix = $listPrefix.ToArray()

    $strComponentRoot = $script:strUserData + '\Components\'
    $intWritten = 0
    $intKept = 0
    $intKeptLocal = 0
    if ($script:objCmdlet.ShouldProcess(('{0} registry keys' -f $arrEntry.Count), 'Write the known-good registry data')) {
        foreach ($objEntry in $arrEntry) {
            $strPath = [string]$objEntry.Path
            $boolComponent = $strPath.StartsWith($strComponentRoot, [StringComparison]::OrdinalIgnoreCase)
            $objKey = $script:objHklm.CreateSubKey($strPath)
            try {
                foreach ($objRecord in @($objEntry.Values)) {
                    $objWrite = [pscustomobject]@{ Name = [string]$objRecord.Name; Kind = [string]$objRecord.Kind; Data = $objRecord.Data }
                    if (($objWrite.Kind -eq 'String') -or ($objWrite.Kind -eq 'ExpandString')) {
                        $objWrite.Data = Convert-InstallPathPrefix -Text ([string]$objWrite.Data) -PrefixMap $arrPrefix
                    }
                    if ($boolComponent) {
                        $objExisting = $objKey.GetValue($objWrite.Name, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
                        if ($null -ne $objExisting) {
                            if (-not [string]::Equals([string]$objExisting, [string]$objWrite.Data, [StringComparison]::OrdinalIgnoreCase)) {
                                Write-KitLog -Message ('Component {0}: the local path {1} is kept; the kit has {2}.' -f $strPath.Substring($strComponentRoot.Length), $objExisting, $objWrite.Data)
                                $intKept++
                            }
                            continue
                        }
                    }
                    $objExisting = $objKey.GetValue($objWrite.Name, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
                    if (Test-KitLocalValueKept -Path $strPath -Name $objWrite.Name -ExistingValue $objExisting) {
                        $intKeptLocal++
                        continue
                    }
                    Set-RegistryValueRecord -Key $objKey -Record $objWrite
                    $intWritten++
                }
            } finally {
                $objKey.Close()
            }
        }
        Write-KitLog -Message ('Registry: {0} value(s) written, {1} component path(s) and {2} source list or LocalPackage value(s) of this computer kept.' -f $intWritten, $intKept, $intKeptLocal)
    }

    foreach ($objProduct in $arrProduct) {
        $strKitFolder = Join-Path -Path $strKitRoot -ChildPath ([string]$objProduct.KitFolder)
        if (([string]$objProduct.SourceOrigin -eq 'PackageCache') -and (-not [string]::IsNullOrEmpty([string]$objProduct.OriginalSourceFolder))) {
            Restore-KitFile -KitFolder $strKitFolder -TargetFolder ([string]$objProduct.OriginalSourceFolder)
        }
        $objInstallerProperty = $objProduct.PSObject.Properties['KitInstallerFolder']
        if (($null -ne $objInstallerProperty) -and (-not [string]::IsNullOrEmpty([string]$objInstallerProperty.Value))) {
            Restore-KitFile -KitFolder (Join-Path -Path $strKitRoot -ChildPath ([string]$objInstallerProperty.Value)) -TargetFolder (Join-Path -Path $env:SystemRoot -ChildPath ('Installer\' + [string]$objProduct.ProductCode))
        }
        foreach ($objPatch in @($objProduct.Patches)) {
            $strLocal = [string]$objPatch.LocalPackage
            $strRegistered = [string](Get-RegistryValueData -Path ($script:strUserData + '\Patches\' + [string]$objPatch.PackedPatchCode) -Name 'LocalPackage')
            if ((-not [string]::IsNullOrWhiteSpace($strRegistered)) -and (Test-Path -LiteralPath $strRegistered -PathType Leaf)) {
                continue
            }
            if ((-not [string]::IsNullOrEmpty($strLocal)) -and (-not (Test-Path -LiteralPath $strLocal -PathType Leaf))) {
                $strKitPatch = Join-Path -Path (Join-Path -Path $strKitRoot -ChildPath ([string]$objPatch.KitFolder)) -ChildPath ([string]$objPatch.PackageName)
                if ($script:objCmdlet.ShouldProcess($strLocal, 'Restore the cached patch package')) {
                    [System.IO.File]::Copy($strKitPatch, $strLocal, $false)
                    Write-KitLog -Message ('Restored {0}' -f $strLocal)
                }
            }
        }
    }
    foreach ($objParent in $arrParent) {
        if ((-not [string]::IsNullOrEmpty([string]$objParent.KitBundleFolder)) -and (-not [string]::IsNullOrEmpty([string]$objParent.BundleCachePath))) {
            Restore-KitFile -KitFolder (Join-Path -Path $strKitRoot -ChildPath ([string]$objParent.KitBundleFolder)) -TargetFolder (Split-Path -Path ([string]$objParent.BundleCachePath) -Parent)
        }
    }

    $hashsetSourceFailed = New-Object -TypeName 'System.Collections.Generic.HashSet[string]' -ArgumentList ([StringComparer]::OrdinalIgnoreCase)
    foreach ($objProduct in $arrProduct) {
        $boolAdded = Add-KitSourceListEntry -ProductCode ([string]$objProduct.ProductCode) -Folder (Join-Path -Path $strKitRoot -ChildPath ([string]$objProduct.KitFolder)) -PackageName ([string]$objProduct.PackageName)
        if (-not $boolAdded) {
            [void]$hashsetSourceFailed.Add([string]$objProduct.ProductCode)
        }
        foreach ($objPatch in @($objProduct.Patches)) {
            $boolAdded = Add-KitSourceListEntry -ProductCode ([string]$objProduct.ProductCode) -PatchCode ([string]$objPatch.PatchCode) -Folder (Join-Path -Path $strKitRoot -ChildPath ([string]$objPatch.KitFolder)) -PackageName ([string]$objPatch.PackageName)
            if (-not $boolAdded) {
                [void]$hashsetSourceFailed.Add([string]$objProduct.ProductCode)
            }
        }
    }

    $strMsiexec = Join-Path -Path $env:SystemRoot -ChildPath 'System32\msiexec.exe'
    $listResult = New-Object -TypeName 'System.Collections.Generic.List[pscustomobject]'
    foreach ($objProduct in $arrProduct) {
        if ($hashsetSourceFailed.Contains([string]$objProduct.ProductCode)) {
            Write-KitLog -Message ('{0}: Windows Installer did not accept the kit source. The repair of this product did not run.' -f $objProduct.ProductName) -Level Warning
            $objResult = [pscustomobject]@{ Step = 'Repair'; Code = [string]$objProduct.ProductCode; Name = [string]$objProduct.ProductName; ExitCode = -1; Result = 'Failed'; LogPath = '' }
            $listResult.Add($objResult)
            $objResult
            continue
        }
        $strLog = Join-Path -Path $strRunFolder -ChildPath ('{0}-repair.log' -f $objProduct.ProductCode)
        $strArguments = '/fvomus {0} /qn /norestart /l*v "{1}"' -f $objProduct.ProductCode, $strLog
        $objResult = Invoke-ProcessStep -FilePath $strMsiexec -ArgumentText $strArguments -Step 'Repair' -Code ([string]$objProduct.ProductCode) -Name ([string]$objProduct.ProductName) -LogPath $strLog
        $listResult.Add($objResult)
        $objResult
    }
    $boolRepairFailed = (@($listResult | Where-Object { $_.Result -eq 'Failed' }).Count -gt 0)

    if (($Action -eq 'Remove') -and (-not $boolRepairFailed)) {
        foreach ($objResult in @(Invoke-KitRemoval -Manifest $objManifest -RunFolder $strRunFolder)) {
            $listResult.Add($objResult)
            $objResult
        }
    } elseif ($Action -eq 'Remove') {
        Write-KitLog -Message 'The repair failed for one or more products. The uninstall did not run.' -Level Warning
    }

    if (@($listResult | Where-Object { $_.Result -eq 'Failed' }).Count -gt 0) {
        $script:intExitCode = 1
        Write-KitLog -Message ('One or more steps failed. Read the logs in {0}.' -f $strRunFolder) -Level Warning
    } elseif (@($listResult | Where-Object { $_.Result -eq 'RestartRequired' }).Count -gt 0) {
        $script:intExitCode = 3010
        Write-KitLog -Message 'All steps succeeded. A restart is required.'
    } else {
        $script:intExitCode = 0
        Write-KitLog -Message 'All steps succeeded.'
    }
}


function Invoke-KitRemoval {
    # .SYNOPSIS
    # Uninstalls the application of a kit after a successful repair.
    #
    # .DESCRIPTION
    # Runs the cached bundle with /uninstall, or the QuietUninstallString of
    # a setup entry. Then runs msiexec /x with IGNOREDEPENDENCIES=ALL for
    # each product that is still installed, in the reverse order. A product
    # whose dependency provider has a dependent that is not a bundle of the
    # kit is shared and is not uninstalled. Then removes the Uninstall entry
    # and the dependency provider key of each parent entry whose products are
    # all removed, and the package cache folder of a bundle. An entry with no
    # products is removed only when its own uninstall step succeeded.
    #
    # .PARAMETER Manifest
    # The kit manifest.
    #
    # .PARAMETER RunFolder
    # The run folder for the logs.
    #
    # .EXAMPLE
    # @(Invoke-KitRemoval -Manifest $objManifest -RunFolder $strRunFolder)
    #
    # .INPUTS
    # None.
    #
    # .OUTPUTS
    # [System.Management.Automation.PSCustomObject] One record for each
    # process step.
    #
    # .NOTES
    # This function is private to this script; its contract is internal.
    # Version: 1.0.20261214.0
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param (
        [Parameter(Mandatory = $true)]
        [pscustomobject]$Manifest,

        [Parameter(Mandatory = $true)]
        [string]$RunFolder
    )

    $arrProduct = @($Manifest.Products)
    $hashsetUninstalled = New-Object -TypeName 'System.Collections.Generic.HashSet[string]' -ArgumentList ([StringComparer]::OrdinalIgnoreCase)
    $arrKitBundle = @(@($Manifest.Parents) | Where-Object { [string]$_.Type -eq 'Bundle' } | ForEach-Object { [string]$_.KeyName })
    foreach ($objParent in @($Manifest.Parents)) {
        if ([string]$objParent.Type -eq 'Bundle') {
            $strBundle = [string]$objParent.BundleCachePath
            if ((-not [string]::IsNullOrEmpty($strBundle)) -and (Test-Path -LiteralPath $strBundle -PathType Leaf)) {
                $strLog = Join-Path -Path $RunFolder -ChildPath ('{0}-uninstall.log' -f $objParent.KeyName)
                $objStep = Invoke-ProcessStep -FilePath $strBundle -ArgumentText ('/uninstall /quiet /norestart /log "{0}"' -f $strLog) -Step 'UninstallBundle' -Code ([string]$objParent.KeyName) -Name ([string]$objParent.DisplayName) -LogPath $strLog
                if (@('Succeeded', 'RestartRequired') -contains $objStep.Result) {
                    [void]$hashsetUninstalled.Add([string]$objParent.KeyName)
                }
                $objStep
            }
        } elseif (([string]$objParent.Type -eq 'Setup') -and (-not [string]::IsNullOrEmpty([string]$objParent.QuietUninstallString))) {
            $strCommand = Join-Path -Path $env:SystemRoot -ChildPath 'System32\cmd.exe'
            $objStep = Invoke-ProcessStep -FilePath $strCommand -ArgumentText ('/d /c "{0}"' -f $objParent.QuietUninstallString) -Step 'UninstallSetup' -Code ([string]$objParent.KeyName) -Name ([string]$objParent.DisplayName)
            if (@('Succeeded', 'RestartRequired') -contains $objStep.Result) {
                [void]$hashsetUninstalled.Add([string]$objParent.KeyName)
            }
            $objStep
        }
    }

    $strMsiexec = Join-Path -Path $env:SystemRoot -ChildPath 'System32\msiexec.exe'
    for ($intIndex = $arrProduct.Count - 1; $intIndex -ge 0; $intIndex--) {
        $objProduct = $arrProduct[$intIndex]
        if (-not (Test-RegistryKey -Path ($script:strClassesInstaller + '\Products\' + [string]$objProduct.PackedProductCode))) {
            Write-KitLog -Message ('{0} is not installed any more.' -f $objProduct.ProductName)
            continue
        }
        # IGNOREDEPENDENCIES=ALL also removes a package that other
        # applications need, so check the dependents first.
        $arrShared = @(Get-DependencyProvider | Where-Object { $_.Code -eq [string]$objProduct.ProductCode } | ForEach-Object { $_.Dependents } | Where-Object { $arrKitBundle -notcontains $_ } | Sort-Object -Unique)
        if ($arrShared.Count -gt 0) {
            Write-KitLog -Message ('{0} is shared: {1} also need(s) it. It is not uninstalled.' -f $objProduct.ProductName, ($arrShared -join ', ')) -Level Warning
            continue
        }
        $strLog = Join-Path -Path $RunFolder -ChildPath ('{0}-uninstall.log' -f $objProduct.ProductCode)
        Invoke-ProcessStep -FilePath $strMsiexec -ArgumentText ('/x {0} /qn /norestart IGNOREDEPENDENCIES=ALL /l*v "{1}"' -f $objProduct.ProductCode, $strLog) -Step 'Uninstall' -Code ([string]$objProduct.ProductCode) -Name ([string]$objProduct.ProductName) -LogPath $strLog
    }

    foreach ($objParent in @($Manifest.Parents)) {
        $arrCode = @(@($objParent.ProductCodes) | Where-Object { -not [string]::IsNullOrEmpty([string]$_) })
        $arrRemaining = @($arrCode | Where-Object { Test-RegistryKey -Path ($script:strClassesInstaller + '\Products\' + (ConvertTo-PackedGuid -Guid ([string]$_))) })
        if ($arrRemaining.Count -gt 0) {
            Write-KitLog -Message ('{0}: {1} product(s) are still installed. The entry is kept.' -f $objParent.DisplayName, $arrRemaining.Count) -Level Warning
            continue
        }
        if (($arrCode.Count -eq 0) -and (-not $hashsetUninstalled.Contains([string]$objParent.KeyName))) {
            Write-KitLog -Message ('{0}: the kit has no product of this entry and its uninstall step did not succeed. The entry is kept.' -f $objParent.DisplayName) -Level Warning
            continue
        }
        if (Test-RegistryKey -Path ([string]$objParent.RegistryPath)) {
            if ($script:objCmdlet.ShouldProcess([string]$objParent.RegistryPath, 'Remove the Uninstall entry that has no installed product')) {
                $script:objHklm.DeleteSubKeyTree([string]$objParent.RegistryPath, $false)
                Write-KitLog -Message ('Removed the entry {0}' -f $objParent.RegistryPath)
            }
        }
        if ([string]$objParent.Type -eq 'Bundle') {
            foreach ($objProvider in @(Get-DependencyProvider | Where-Object { $_.Code -eq [string]$objParent.KeyName })) {
                if ($script:objCmdlet.ShouldProcess($objProvider.Path, 'Remove the dependency provider key of the bundle')) {
                    $script:objHklm.DeleteSubKeyTree($objProvider.Path, $false)
                    Write-KitLog -Message ('Removed the key {0}' -f $objProvider.Path)
                }
            }
            $strBundle = [string]$objParent.BundleCachePath
            if (-not [string]::IsNullOrEmpty($strBundle)) {
                $strBundleFolder = Split-Path -Path $strBundle -Parent
                $strBundleNormal = Get-NormalizedFolder -Path $strBundleFolder
                $boolInCache = $false
                foreach ($strPackageCache in @(Get-PackageCacheRoot)) {
                    if ($strBundleNormal.StartsWith($strPackageCache, [StringComparison]::OrdinalIgnoreCase)) {
                        $boolInCache = $true
                    }
                }
                if ($boolInCache -and (Test-Path -LiteralPath $strBundleFolder -PathType Container)) {
                    if ($script:objCmdlet.ShouldProcess($strBundleFolder, 'Remove the package cache folder of the bundle')) {
                        Remove-Item -LiteralPath $strBundleFolder -Recurse -Force
                        Write-KitLog -Message ('Removed the folder {0}' -f $strBundleFolder)
                    }
                }
            }
        }
    }
}


function Restore-KitRegistryBackup {
    # .SYNOPSIS
    # Writes a registry backup of a repair run back to the registry.
    #
    # .DESCRIPTION
    # Writes each key and value of the backup. Keys and values that did not
    # exist when the backup was made are not removed.
    #
    # .PARAMETER Path
    # The registry-backup.json file.
    #
    # .EXAMPLE
    # Restore-KitRegistryBackup -Path 'C:\ProgramData\MsiRepairKit\Kit\20261213-210000\registry-backup.json'
    #
    # .INPUTS
    # None.
    #
    # .OUTPUTS
    # None.
    #
    # .NOTES
    # This function is private to this script; its contract is internal.
    # Version: 1.0.20261213.0
    [CmdletBinding()]
    [OutputType([void])]
    param (
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    $strPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    $arrEntry = @((Read-KitJson -Path $strPath).Entries)
    if (-not $script:objCmdlet.ShouldProcess(('{0} registry keys from {1}' -f $arrEntry.Count, $strPath), 'Restore the registry backup')) {
        return
    }
    $intWritten = 0
    foreach ($objEntry in $arrEntry) {
        $objKey = $script:objHklm.CreateSubKey([string]$objEntry.Path)
        try {
            foreach ($objRecord in @($objEntry.Values)) {
                Set-RegistryValueRecord -Key $objKey -Record $objRecord
                $intWritten++
            }
        } finally {
            $objKey.Close()
        }
    }
    Write-KitLog -Message ('Restored {0} value(s) in {1} key(s).' -f $intWritten, $arrEntry.Count)
}
#endregion Repair


#region Main
if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) {
    throw 'This script runs only on Windows.'
}
if ([Environment]::Is64BitOperatingSystem -and (-not [Environment]::Is64BitProcess)) {
    throw 'Run this script in 64-bit PowerShell. A 32-bit session sees the registry through the WOW6432Node view.'
}

$script:objHklm = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
try {
    switch ($PSCmdlet.ParameterSetName) {
        'Capture' {
            $arrKeyName = @()
            if ($PSBoundParameters.ContainsKey('ArpKeyName')) {
                $arrKeyName = $ArpKeyName
            }
            $arrAdditional = @()
            if ($PSBoundParameters.ContainsKey('AdditionalSourcePath')) {
                $arrAdditional = $AdditionalSourcePath
            }
            New-MsiRepairKit -ArpKeyName $arrKeyName -OutputPath $OutputPath -AdditionalSourcePath $arrAdditional -IncludeSystemComponent:$IncludeSystemComponent -NoGridView:$NoGridView
        }
        'Repair' {
            try {
                Invoke-MsiRepairKitAction -KitPath $KitPath -Action $Action -AllowMissingRegistration:$AllowMissingRegistration
            } catch {
                $script:intExitCode = 1
                Write-KitLog -Message $_.Exception.Message -Level Warning
                Write-Error -ErrorRecord $_ -ErrorAction Continue
            }
        }
        'Restore' {
            Restore-KitRegistryBackup -Path $RestoreBackupPath
        }
    }
} finally {
    $script:objHklm.Close()
    $script:strLogFile = $null
}

if ($PSCmdlet.ParameterSetName -eq 'Repair') {
    exit $script:intExitCode
}
#endregion Main
