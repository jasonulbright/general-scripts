# MECM

Scripts for Microsoft Configuration Manager (ConfigMgr). The folder is named `MECM` for historic reasons. Most scripts need the ConfigMgr console, which provides the `ConfigurationManager` PowerShell module.

## Subfolders

| Folder | Purpose |
|--------|---------|
| [`Applications/`](Applications/) | Creators for ConfigMgr applications. Today: `SpecExec/`, six speculative-execution remediation applications. |
| [`CI-CB/`](CI-CB/) | Builders for Configuration Items and Configuration Baselines, grouped by category (Compliance, Configuration, CVE-Remediation, Hardening, Maintenance). |
| [`Collections/`](Collections/) | Creators for device collections that are built from hardware-inventory queries. |
| [`Scanner-Inventory/`](Scanner-Inventory/) | Inventory of connected scanners with ConfigMgr Run Scripts and CMPivot. |
| [`WinPE/`](WinPE/) | WinPE and operating system deployment helpers. Today: `OSD-ComputerSetup/`. |
| [`WinReset/`](WinReset/) | Zero-touch remote factory reset with automatic domain rejoin. |
| [`cachebaseline/`](cachebaseline/) | Baseline that clears non-persistent client cache content on a schedule. |
| [`client-check/`](client-check/) | Self-service diagnostic that writes an HTML client health report. |

## Scripts in this folder

| File | Purpose |
|------|---------|
| [`ConfigMgrSiteDrive.Tests.ps1`](ConfigMgrSiteDrive.Tests.ps1) | Pester tests for the site drive step of the ConfigMgr scripts. |
| [`ConfigMgrImport.Tests.ps1`](ConfigMgrImport.Tests.ps1) | Pester tests for the console module import of the ConfigMgr scripts. |
| `Get-AppDeploymentVersionReport.ps1` | Read-only and standalone (no console module). Compares each deployed application with the Add or Remove Programs inventory of the site database, finds the lowest installed version, and lists what a deployment needs: deployed version, install and uninstall command, content location, detection, existing deployments and a collection query for the devices below the deployed version. Optional CSV and JSON export. |
| `Start-AppVersionUpgrade.ps1` | Part 4. WPF window over the three scripts above, in the style of the other small GUIs. **1. Scan** lists the deployed applications with the deployed version, the lowest installed version and the installs below. Tick the rows, then **2. Create collections** (limiting collection required, name or ID) and **3. Deploy** (purpose, deadline, notification, optional DP group). Each action asks once for the ticked rows. The work runs in a background runspace, and the log shows the collection name, query and ID and the deployment ID. Settings go to `%APPDATA%\AppVersionUpgrade\settings.json`. The scripts must sit in the same folder. Start with `powershell.exe -NoProfile -STA -File .\Start-AppVersionUpgrade.ps1`. |
| `New-AppVersionCollections.ps1` | Part 2 of 3. Reads the JSON of `Get-AppDeploymentVersionReport.ps1` and creates the collection `<App> - LT <DisplayVersion>` for every application with installs below its deployed version. Query rule from the report, incremental updates off, full update every 7 days, limiting collection required (`-LimitingCollectionName` or `-LimitingCollectionId`), prompt Yes / No / Yes to All / Cancel. Lists name, query and collection ID, and writes JSON and CSV for part 3. |
| `New-AppVersionDeployments.ps1` | Part 3 of 3. Reads the JSON of part 2 and creates an install deployment of each application to its `LT` collection. Default: Required, available now, deadline in 7 days, follows maintenance windows. `-DeployPurpose Available` has no deadline. Checks the application, version, collection and existing deployments first, asks Yes / No / Yes to All / Cancel, and lists the deployment IDs. |
| `Export-MECMCredential.ps1` | Generates AES-encrypted credential files (`mecm.key`, `mecm.user`, `mecm.pass`) for `OSD-ComputerSetup.ps1` during WinPE imaging. Run it once on an admin workstation. |
| `Set-MECMManagementPoint.ps1` | Forces ConfigMgr clients to use one management point. It cleans the cached management point references in the registry, WMI and the client data stores, then restarts `CCMExec`. Supports a batch run over PowerShell remoting. |
| `deploy-allapps.ps1` | Creates a Required Install deployment for every application on a target collection. Lab and first-pass helper. It has no guard against a broad collection, so point it at a small test collection. |
| `deploy-undeployedapps.ps1` | Creates a Required Install deployment only for applications that have no deployment anywhere. Safe to run again. |
| `distribute-allcontent.ps1` | Distributes the content of every application to a distribution point group. Optional `-NamePattern` filter. "Already targeted" is not an error. |
| `remove-allapps.ps1` | Removes every application in the site. Refuses to run while any application still has a deployment. |
| `remove-alldeployments.ps1` | Removes every application deployment in the site, on all collections. Destructive. For lab resets. |
| `remove-appdeployments.ps1` | Removes all deployments of one application, after a review and a confirmation. |
| `remove-deploymentsbypattern.ps1` | Removes every deployment of pattern-matched applications on one collection. Creates nothing new. |
| `set-availabledeployment.ps1` | Switches pattern-matched applications from any existing deployment to an Available deployment on a collection. |
| `switch-deploymentstouninstall.ps1` | For every application in the site, removes any existing deployment on a collection and creates a Required Uninstall deployment there. `-KeepInstalledPattern` skips applications such as system dependencies and runtimes. |

The `remove-*`, `switch-*` and `set-*` scripts change a site. Run them on a lab site first.
