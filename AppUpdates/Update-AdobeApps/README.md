# Update-AdobeApps

Updates the applications that Adobe Creative Cloud installed (Photoshop, Illustrator, Acrobat and the others) with Adobe Remote Update Manager (RUM).

| File | Purpose |
|---|---|
| `Update-AdobeApps.ps1` | Runs `RemoteUpdateManager.exe`, which downloads and installs the available updates. Returns its exit code, or 2 when RUM is not installed. |

## Requirements

RUM must be on the computer. It comes from the Adobe Admin Console, as a tool download or with a package. Run the script as administrator or SYSTEM, with the Adobe applications closed.

## Usage

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Update-AdobeApps.ps1
```

RUM writes `RemoteUpdateManager.log` in the temp folder of the account that runs it.

The script was not tested with a real RUM and Adobe applications.

## Sources

- [Adobe Remote Update Manager overview](https://helpx.adobe.com/enterprise/using/using-remote-update-manager.html)
- [RUM syntax and log reference](https://helpx.adobe.com/business/enterprise/deploy-apps-updates/adobe-remote-update-manager/rum-syntax-log-reference.html)
