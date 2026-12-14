# SSMS

Tools that keep SQL Server Management Studio (SSMS) 21 and 22 up to date.

## Contents

| File | Purpose |
|------|---------|
| `Update-SSMS.ps1` | Silently updates each installed SSMS 21 and SSMS 22 instance when the installer on hand (an offline layout or `vs_SSMS.exe`) is newer than the installed version. Before the first update it makes sure that the policy value `HKLM\SOFTWARE\Policies\Microsoft\VisualStudio\Setup\RemoveOos` is `1` (REG_DWORD, remove out-of-support components during updates). It also sets the per-instance update settings "remove out-of-support components" and "add recommended components on update" with `setup.exe modifySettings --removeOos true --includeRecommended true`. Then it runs `vs_SSMS.exe update --installPath <path> --quiet --wait --norestart --removeOos true` (plus `--noWeb` for a layout). An instance that is current is not changed. Writes `%windir%\Logs\Update-SSMS.log`. |

## Use

Put the SSMS 21 and SSMS 22 offline layouts in the folder of the script, one layout in each subfolder (for example `SSMS21\` and `SSMS22\`), or give their paths with `-InstallerPath`. Run the script as an administrator:

```powershell
.\Update-SSMS.ps1
.\Update-SSMS.ps1 -InstallerPath '\\server\share\SSMS22_Layout' -Force
.\Update-SSMS.ps1 -WhatIf
```

`-Force` stops the processes that run from the instance folder, then passes `--force` to the installer. Unsaved work in SSMS is lost. (`--force` alone leaves an SSMS of another session open and returns 3010 with the old files in place.) Without it, the installer returns 1003 or 8006 when SSMS is in use. `-IncludePreview` also updates Preview channel instances. `-SkipUpdateSettings` skips `modifySettings`.

The per-instance settings are stored in `%ProgramData%\Microsoft\VisualStudio\Packages\_Instances\<id>\state.json`, under `properties` (`removeOos`, `includeRecommended`).

A `vs_SSMS.exe` without layout files carries only the minor version (for example 22.13.0). An installed build of the same minor version counts as current. Use an offline layout to compare full build numbers.

## Exit codes

| Code | Meaning |
|------|---------|
| 0 | All instances are current or were updated, or no SSMS 21 or 22 is installed. |
| 2 | No usable installer with a readable version for an instance. |
| 740 | Not run as an administrator. |
| 1603 | Script error, or the installed version after the update does not match the installer. |
| 3010 | Updated. A restart is needed. |
| Other | The first failing exit code of the SSMS installer (for example 1001, 1003, 1618, 8006). |

## Requirements

Windows PowerShell 5.1 or PowerShell 7, elevated. The SSMS installer logs are in `%TEMP%` (`ssms_bootstrapper*`, `ssms_client*`, `ssms_setup*`).

## Sources

- [Configure policies for enterprise deployments](https://learn.microsoft.com/visualstudio/install/configure-policies-for-enterprise-deployments)
- [SSMS command-line parameters](https://learn.microsoft.com/ssms/install/command-line-parameters)
- [SSMS command-line examples](https://learn.microsoft.com/ssms/install/command-line-examples)
- [Create an offline installation of SSMS](https://learn.microsoft.com/ssms/install/create-offline)
- [Tools for managing Visual Studio instances](https://learn.microsoft.com/visualstudio/install/tools-for-managing-visual-studio-instances)
