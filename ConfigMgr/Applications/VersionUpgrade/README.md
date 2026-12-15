# AppVersionUpgrade

Finds ConfigMgr applications whose deployed version is newer than the versions that clients have installed, makes a collection of the devices below that version, and deploys the application to it.

Run the scripts in order, or use the window, which runs them for you. Keep the four files together: the window finds the other three in its own folder.

## Contents

| File | Purpose |
|------|---------|
| `Get-AppDeploymentVersionReport.ps1` | Part 1. Read-only and standalone (no console module). Reads the deployed applications from the SMS Provider and the Add or Remove Programs inventory from the site database, matches them (MSI product code, then normalized name, optional `-NameMapPath` and `-LooseMatch`), and reports the deployed version, the lowest and highest installed version, the installs below the deployed version, the deployment type data (install and uninstall command, content location, detection), the existing deployments, and a WQL query for the devices below. `-OutputPath` writes a CSV and a JSON file. |
| `New-AppVersionCollections.ps1` | Part 2. Reads the JSON of part 1 and creates the device collection `<App> - LT <DisplayVersion>` for every application with installs below its deployed version. The query rule comes from the report, incremental updates are off, the full update runs every 7 days, and a limiting collection is required (`-LimitingCollectionName` or `-LimitingCollectionId`). Asks Yes / No / Yes to All / Cancel. Lists name, query and collection ID and writes JSON and CSV for part 3. |
| `New-AppVersionDeployments.ps1` | Part 3. Reads the JSON of part 2 and creates an install deployment of each application to its `LT` collection. Default: Required, available now, deadline in 7 days, follows maintenance windows. `-DeployPurpose Available` has no deadline. Checks the application, its version, the collection and existing deployments first, asks Yes / No / Yes to All / Cancel, and lists the deployment IDs. |
| `Start-AppVersionUpgrade.ps1` | Part 4. WPF window over parts 1 to 3. **Scan**, tick the applications, **Create collections**, **Deploy**. One confirmation per action for the ticked rows. The work runs in a background runspace and the log shows the collection names, queries, IDs and deployment IDs. Settings go to `%APPDATA%\AppVersionUpgrade\settings.json`. |

## Requirements

| Requirement | Details |
|---|---|
| PowerShell | Windows PowerShell 5.1 or PowerShell 7 on Windows. The window needs STA (the default). |
| Part 1 | Read access to the SMS Provider (Read-only Analyst or better) and `db_datareader` on the site database. No console needed. |
| Parts 2 and 3 | The ConfigMgr console (the `ConfigurationManager` module) and the rights to create device collections (Collection Manager role) and application deployments (Application Administrator role). |

## Usage

```powershell
# The window
powershell.exe -NoProfile -STA -File .\Start-AppVersionUpgrade.ps1

# The scripts, one by one
.\Get-AppDeploymentVersionReport.ps1 -SiteCode PS1 -SMSProvider sccm01.contoso.com -OutputPath C:\Reports
.\New-AppVersionCollections.ps1 -SiteCode PS1 -SMSProvider sccm01.contoso.com `
    -ReportPath C:\Reports\AppDeploymentVersionReport-PS1-<stamp>.json -LimitingCollectionName 'All Workstations'
.\New-AppVersionDeployments.ps1 -SiteCode PS1 -SMSProvider sccm01.contoso.com `
    -CollectionsPath C:\Reports\AppVersionCollections-PS1-<stamp>.json
```

## Behavior to know

- Matching an application to the inventory is by name unless the deployment type has an MSI product code. Check the match column, and use `-NameMapPath` for the wrong ones.
- The counts are installs, not devices. A device with both the 32-bit and the 64-bit copy counts twice.
- The deployed version comes from the **Software version** field of the application. Without it, the script takes a version from the name, or marks the application as unknown.
- A collection or a deployment that already exists is never changed.
- The scripts do not check where the content is. Distribute it first, or give `-DistributionPointGroupName` to part 3 (or the DP group box in the window).
- Start with a lab site or a small limiting collection. The scripts were written against the Microsoft Learn schema and the patterns of the `collection-manager` and `app-packager` repositories, and checked by reading, not by a run.
