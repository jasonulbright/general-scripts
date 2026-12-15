# Update-AdobeApps

Silently updates the applications that Adobe Creative Cloud installed (Photoshop, Illustrator, Acrobat and the others) with Adobe Remote Update Manager (RUM).

| File | Purpose |
|---|---|
| `Update-AdobeApps.ps1` | Runs `RemoteUpdateManager.exe`, which downloads and installs the available updates. Returns its exit code, or 2 when RUM is not installed. |

## Requirements

RUM must be on the computer. It comes from the Adobe Admin Console, as a tool download or with a package. Run the script as administrator or SYSTEM, with the Adobe applications closed.

## Usage

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Update-AdobeApps.ps1
```

The script was not tested with a real RUM and Adobe applications.

## Vendor documentation

The script passes no switches to RUM.

| What the script relies on | Adobe documentation |
|---|---|
| RUM is a command line tool: updates install remotely, with no sign-in to the computer by an admin. | [RUM overview](https://helpx.adobe.com/enterprise/using/using-remote-update-manager.html) |
| RUM installs patches and minor updates. It does not install a new major version; that needs a new package from the Admin Console or the Creative Cloud desktop app. | [RUM overview](https://helpx.adobe.com/enterprise/using/using-remote-update-manager.html) |
| With no `--action`, RUM downloads and installs the applicable updates. | [RUM command reference](https://helpx.adobe.com/business/enterprise/deploy-apps-updates/adobe-remote-update-manager/rum-syntax-log-reference.html), [RUM overview](https://helpx.adobe.com/enterprise/using/using-remote-update-manager.html) |
| RUM is at `C:\Program Files (x86)\Common Files\Adobe\OOBE_Enterprise\RemoteUpdateManager` when a package with RUM enabled is deployed. It is also a download under **Packages > Tools** in the Admin Console. | [RUM overview](https://helpx.adobe.com/enterprise/using/using-remote-update-manager.html) |
| RUM needs administrator rights, and the applications to update must be closed. | [RUM overview](https://helpx.adobe.com/enterprise/using/using-remote-update-manager.html) |
| Exit code 0: updated or already current. 1: generic error. 2: one or more updates did not install. | [RUM command reference](https://helpx.adobe.com/business/enterprise/deploy-apps-updates/adobe-remote-update-manager/rum-syntax-log-reference.html) |
| RUM writes `RemoteUpdateManager.log` in `%temp%`. | [RUM command reference](https://helpx.adobe.com/business/enterprise/deploy-apps-updates/adobe-remote-update-manager/rum-syntax-log-reference.html) |
