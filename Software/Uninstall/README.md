# Uninstall

Tools that remove installed applications.

## Contents

| File | Purpose |
|------|---------|
| `Uninstall-Application.ps1` | Finds an application in Add or Remove Programs by name, version and publisher, and uninstalls it silently. Reads the machine entries (64-bit and 32-bit) and the user entries (as SYSTEM: every loaded user hive). For Windows Installer it runs `msiexec.exe /x {ProductCode} /qn /norestart REBOOT=ReallySuppress` with a verbose log. For an EXE it runs the QuietUninstallString, or adds the silent switches of the detected installer (Inno Setup, NSIS, WiX Burn, InstallShield, Squirrel) to the UninstallString. `-Arguments` adds to or replaces the arguments. Waits for every process that the uninstaller starts, checks that the entry is gone, and returns a clear exit code. |

## Entries of other users

As SYSTEM, the script lists the entries of other users but does not uninstall them (exit code 9002). The user writes the uninstall command of such an entry, so it would let that user run code as SYSTEM. Run the script as that user.

## Parameters

| Parameter | Use |
|-----------|-----|
| `-Name` | DisplayName. Wildcards are allowed. Required. |
| `-ExactName` | Treat `-Name` as literal text. |
| `-Version` | DisplayVersion: exact, wildcard, or an equal version number (`1.2` equals `1.2.0.0`). A value with other text (`1.2-beta`) or more than four groups matches only by its text. |
| `-MinimumVersion`, `-MaximumVersion` | Version range, both ends included. |
| `-Publisher` | Publisher. Wildcards are allowed. |
| `-Scope` | `All` (default), `Machine` or `User`. |
| `-IncludeSystemComponent` | Also select entries that are part of another product (SystemComponent, ParentKeyName, updates). |
| `-All` | Uninstall every match. Without it, more than one match stops the script (exit code 9001). |
| `-ListOnly` | List the matches and their commands. Runs nothing. |
| `-WhatIf`, `-Confirm` | Standard. |
| `-Arguments`, `-ArgumentMode` | Text to add (`Append`, default) or to use as the arguments (`Replace`). |
| `-InstallerType` | `Auto` (default), `Msi`, `Inno`, `Nsis`, `Burn`, `InstallShield`, `Squirrel` or `Exe`. |
| `-TimeoutMinutes` | Wait limit, 1 to 1440. The default is 30. |
| `-LogFolder` | Folder for the script log and the installer logs. The default is `%windir%\Logs\Uninstall-Application` (administrator) or `%TEMP%\Uninstall-Application`. |
| `-FailIfNotFound` | Return 1605 when no entry matches. |

## Exit codes

| Code | Meaning |
|------|---------|
| 0 | Removed, or nothing to do (no match, `-ListOnly`, `-WhatIf`). |
| 1605 | No match with `-FailIfNotFound`, or msiexec does not know the product and the entry is still present. |
| 1641, 3010 | Removed. A restart started, or a restart is needed. |
| 740 | A machine entry or another user's entry needs an administrator. |
| 1460 | The uninstaller still runs at the timeout. |
| 1603 | Script error, or the uninstaller did not start. |
| 9001 | More than one match and no `-All`. Nothing ran. |
| 9002 | No silent command: an EXE of unknown type with no QuietUninstallString and no `-Arguments`, ClickOnce, a missing uninstaller, or another user's entry. |
| 9003 | The uninstaller returned 0, but the entry is still present. |
| Other | The exit code of the uninstaller. |

## Examples

```powershell
.\Uninstall-Application.ps1 -Name '7-Zip*' -Version '24.09'
.\Uninstall-Application.ps1 -Name 'Notepad++*' -ListOnly
.\Uninstall-Application.ps1 -Name 'Java 8 Update*' -MaximumVersion '8.0.4310' -All
.\Uninstall-Application.ps1 -Name 'Legacy Tool' -Arguments '-s -f1"C:\Temp\uninstall.iss"'
.\Uninstall-Application.ps1 -Name 'Vendor App' -Arguments '/quiet /noreboot' -ArgumentMode Replace
```

## Requirements

PowerShell 5.1 or later. A machine entry needs an elevated session. An entry whose uninstaller file is missing cannot be uninstalled: use `Windows/Registry/Remove-AppRegistryEntries.ps1` to remove it.
