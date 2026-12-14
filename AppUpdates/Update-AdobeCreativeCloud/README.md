# Update-AdobeCreativeCloud

Silently updates the Adobe Creative Cloud desktop app when the installer is newer than the installed copy. When the installed copy is current, the script changes nothing and returns 0.

| File | Purpose |
|---|---|
| [Update-AdobeCreativeCloud.ps1](Update-AdobeCreativeCloud.ps1) | The update script. `Get-Help .\Update-AdobeCreativeCloud.ps1 -Full` shows every parameter. |

## Usage

```powershell
# Standalone installer
.\Update-AdobeCreativeCloud.ps1 -InstallerPath 'D:\Source\ACC\Set-up.exe' -TargetVersion 6.11.1.1

# Admin Console package (Build folder)
.\Update-AdobeCreativeCloud.ps1 -InstallerPath 'D:\Source\ACC\Build\setup.exe' -TargetVersion 6.7.0.278 -InstallLanguage en_US

# Show what would happen
.\Update-AdobeCreativeCloud.ps1 -InstallerPath 'D:\Source\ACC\Set-up.exe' -TargetVersion 6.11.1.1 -WhatIf
```

ConfigMgr program or task sequence step:

```
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Update-AdobeCreativeCloud.ps1 -InstallerPath "%~dp0Set-up.exe" -TargetVersion 6.11.1.1
```

Run it with administrative rights (SYSTEM in ConfigMgr).

## What it does

1. Reads the installed version: `DisplayVersion` of the Add or Remove Programs entry named `Adobe Creative Cloud` (64-bit and 32-bit views). When no entry has a version, it reads the file version of `Adobe\Adobe Creative Cloud\ACC\Creative Cloud.exe` under Program Files or Program Files (x86).
2. Reads the installer version: `-TargetVersion`, else the `ProductVersion` property of the `.msi`. An `.exe` installer needs `-TargetVersion`: its file version is the version of the installer engine (for example 2.14), not of the desktop app.
3. Stops when the installed copy is the same version or newer (exit 0), or when the app is not installed and `-InstallIfMissing` is not set (exit 3).
4. Prepares the computer:
   - Waits until no other installation runs: the Adobe processes `Set-up` and `PDApp`, and the Windows Installer execution mutex.
   - Writes the `AppsPanel` setting of `ServiceConfig.xml` to the log. It does not change the file.
   - Stops the desktop app processes (`Creative Cloud`, `Adobe Desktop Service`, `CCXProcess`, `CoreSync` and the other processes under the desktop app folders). Creative Cloud applications such as Photoshop keep running. `-LeaveProcessesRunning` skips this step.
5. Runs the installer silently:
   - `.exe`: `<installer> --silent [--INSTALLLANGUAGE=<language>]`, from the installer folder.
   - `.msi`: `msiexec.exe /i <package> /qn /norestart /l*v <log>.msi.log`.
6. Waits for `Set-up` and `PDApp` to end, reads the installed version again, and checks that it is the installer version or later.

## Update and removal settings

Adobe documents no machine registry value and no machine file that sets the app update options. These options exist, and the script does not set them:

| Option | Where Adobe sets it |
|---|---|
| Auto-update of the Creative Cloud applications | Admin Console, product profile, self-service policies: "Automatically update all applications" and the "Enforce Auto-update" policy. A package can also hide auto-update ("Creative Cloud Desktop Options"). Then each user turns on the Auto-update toggle in the desktop app. |
| Remove older versions | A per-user choice in the desktop app: Apps, Manage updates, Advanced options, "Remove older versions". It shows only when auto-update is on. |
| Apps panel (install and update apps from the desktop app) | `C:\Program Files (x86)\Common Files\Adobe\OOBE\Configs\ServiceConfig.xml`, `AppsPanel` `visible`. The script reads it only. |

The desktop app updates in place. No older desktop app version stays installed, so there is no "remove old components" step for the desktop app itself. Adobe Remote Update Manager does not update the desktop app (Adobe community manager answer, 2021). It updates the Creative Cloud applications.

## The web installer

`Creative_Cloud_Set-Up.exe` from adobe.com did not install silently in a test as SYSTEM (2026-12-14, version 2.14.0.111). With `--silent` it installed nothing: it opened a WebView2 window on the signed-in user's desktop, with its data folder in the SYSTEM temp folder, which that user cannot write to. The user got the message "Microsoft Edge can't read and write to its data directory", and the script returned 5 at the time limit. Silent deployment needs a package from the Adobe Admin Console. Such a package was not tested.

## Exit codes

| Code | Meaning |
|---|---|
| 0 | Updated, or the installed copy is already current (also `-WhatIf`). |
| 3010 | Updated. A restart is required. |
| 1 | The installer returned an error code. The log has the code. |
| 2 | Bad input: the installer is missing or of an unknown type, or no installer version was read. |
| 3 | The desktop app is not installed, and `-InstallIfMissing` is not set. Nothing changed. |
| 4 | Another installation still ran at the end of the wait. Nothing changed. |
| 5 | The installer did not end within `-TimeoutMinutes`. |
| 6 | The installer reported success, but the installed version is still lower than the installer version. |

## Log

`%windir%\CCM\Logs\Update-AdobeCreativeCloud.log` when the ConfigMgr client log folder exists, otherwise `%windir%\Temp\Update-AdobeCreativeCloud.log`. `-LogPath` sets another file. A file larger than 1 MB is renamed to `.lo_`.

## Sources

- Adobe, Deploy Adobe packages with Configuration Manager: `setup.exe --silent --ADOBEINSTALLDIR=... --INSTALLLANGUAGE=en_US`. https://helpx.adobe.com/enterprise/kb/deploy-packages-using-sccm.html
- Adobe, Troubleshoot silent Creative Cloud installation issues: `setup.exe --silent`, `msiexec /i ... /quiet`, the `msiexec`, `PDApp` and `Set-up` processes. https://helpx.adobe.com/creative-cloud/kb/troubleshoot-silent-creative-cloud-installation-issues.html
- Adobe, Customize using the ServiceConfig file: `AppsPanel`. https://helpx.adobe.com/business/enterprise/deploy-apps-updates/customize-end-user-experience/customize-using-serviceconfig-file.html
- Adobe, Apply self-service policies: "Automatically update all applications", "Enforce Auto-update". https://helpx.adobe.com/ca/enterprise/using/manage-self-service-policies.html
- Adobe, Update Creative Cloud apps automatically: "Remove older versions". https://helpx.adobe.com/creative-cloud/apps/manage-apps/creative-cloud-apps/update-creative-cloud-apps-automatically.html
- Adobe, Teams and enterprise Creative Cloud desktop app release notes: package option to hide auto-update (5.4.1). https://helpx.adobe.com/ie/enterprise/kb/ccda-teams-enterprise-release-notes.html
- Adobe community, Does Remote Update Manager apply Creative Cloud desktop updates (answer by an Adobe community manager, 2021-04-12): no. https://community.adobe.com/t5/enterprise-teams-discussions/does-remote-update-manager-apply-creative-cloud-desktop-updates/m-p/11964008
- Adobe, RUM syntax and log reference. https://helpx.adobe.com/business/enterprise/deploy-apps-updates/adobe-remote-update-manager/rum-syntax-log-reference.html

The `Adobe Creative Cloud` uninstall entry, the `Creative Cloud.exe` path and the desktop app process names are not in Adobe documentation. They come from installed computers.
