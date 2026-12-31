# Collection creator GUI

Proof of concept. A WPF window that discovers installed software in ConfigMgr and creates device collections from the checked rows. It is based on [Step 1 of DotNetCleanup](../DotNetCleanup/Step1-Create-DotNetCollections.ps1): the same inventory view, the same WQL join, the same periodic schedule, and the same console-folder creation.

Start it from Windows PowerShell 5.1:

```powershell
powershell.exe -STA -File .\Start-CollectionCreatorGui.ps1
```

The window is [CollectionCreatorWindow.xaml](CollectionCreatorWindow.xaml). Discovery, collection creation, rule refresh, and deployment run in a background runspace, so the window stays usable.

## Connect

| Field | Default |
|-------|---------|
| Site code | discovered in the background |
| SQL Server | empty |
| Database | discovered in the background |
| Provider for the CM drive | empty, discovered automatically |
| Discovery name filter | `%`, matched against `ARPDisplayName0` |

Discover reads `v_GS_INSTALLED_SOFTWARE` directly and counts distinct devices for each ARP display name. It includes software inventory from devices that have no computer system inventory record. It also reads `ProductVersion0`; if that column is missing, it runs the query without that column and logs the fallback. Discover uses only SQL and does not load the Configuration Manager module. The version shown in the grid is the version in the ARP display name, or `ProductVersion0` when the name has no version.

## Grid

The grid has a checkbox, the ARP display name, the app name, the version, the bitness, and the device count.

The name filter matches the ARP display name or the app name. The version filter matches the version. **Select filtered** and **Select none** change only the rows that the filters currently show.

## Collection modes and names

The app name is the ARP display name with the version and the bitness removed. Bitness is kept, so x64 and x86 stay separate.

| Mode | Collection name |
|------|-----------------|
| One collection per app, all versions | `<App> (<bitness>)`, for example `Microsoft Windows Desktop Runtime (x64)` |
| One collection per version, EQ | `<App> - EQ <version> (<bitness>)` |
| One collection per version, LT | `<App> - LT <version> (<bitness>)`, for example `Microsoft Windows Desktop Runtime - LT 10.0.12 (x64)` |
| One collection per version, GT | `<App> - GT <version> (<bitness>)` |

If the name has no bitness, the parentheses are omitted.

An all-versions collection matches every discovered ARP display name of that app and bitness.

EQ matches the ARP display name of the checked row.

LT and GT do not use WQL `<` or `>`. WQL compares versions as strings, so `10.0.9` is greater than `10.0.10`. The rule is an `IN` list of the discovered ARP display names whose versions satisfy the comparison when compared as `[version]` values. LT is strictly less than the checked version. GT is strictly greater.

The list is built from the versions discovered at that time. A version that appears later is not added to an existing LT or GT collection. Use **Refresh rules** to rebuild the query rule from the current discovery. Refresh removes the collection's query rules and adds the new rule.

## Preview, dry run, and existing collections

**Preview** lists each planned collection, its status, and the versions in its rule. It checks only the planned names, in batches of up to 500, with a filtered SQL query on `v_Collection.Name`. If that query fails, it checks each planned name with `Get-CMDeviceCollection -Name`. Select a row to see the full WQL.

**Dry run** is on by default. A dry run reports what it would create, refresh, or deploy, and changes nothing.

A collection that already exists is marked **Already exists** and is skipped.

| Field | Default |
|-------|---------|
| Limiting collection | `All Systems`, the Step 1 default. Type the exact name of the device collection. The window never lists all collections. Create looks up only the name entered. |
| Target folder | `Inventory\.NET Runtimes` (relative to the fixed `DeviceCollection\` root label) |
| Refresh every (days) | 7 |

Each collection is handled separately. A failure on one row is logged, and the other rows continue.

## Export

**Export checked rows to removal JSON** writes the format that [Step 4 of DotNetCleanup](../DotNetCleanup/Step4-Deploy-DotNetUninstall.ps1) reads:

```json
{
  "include": [
    { "version": "10.0.12", "bitness": "x64" }
  ],
  "exclude": []
}
```

A version is written when it has three or four numeric parts. Otherwise the major version is written when it can be read. Bitness is written when it is x64 or x86. A row with neither a usable version nor a usable bitness is not exported, and the log names it.

## Deployment helper

This applies to a selected LT collection. The helper looks for one ConfigMgr application:

- For Microsoft Windows Desktop Runtime: `Microsoft Windows Desktop Runtime - <version> (<bitness>)`, using the LT target version.
- Otherwise: `<App> <version>`.
- If the application name pattern box is not empty, that pattern is used. `{App}`, `{Version}`, and `{Bitness}` are replaced.

**Deploy as Required install** is enabled only when the selected plan is LT, the collection exists, and exactly one matching application was found. The deployment is `New-CMApplicationDeployment -DeployAction Install -DeployPurpose Required`, available now, with the deadline date and time from the window, local time. An existing deployment of that application to that collection is skipped.

## Log

The log pane shows progress while a run is active. The background worker writes each line immediately to `%TEMP%\CollectionCreatorGui.log`, with a timestamp and elapsed seconds, so the file shows where a run stopped even if it hangs. Software rows are logged every 1,000 rows. If one step runs for 60 seconds, the log warns about it, and the warning repeats every 60 seconds.

**Cancel** stops the current run and resets the window. Cancelling Create, Refresh rules, or a deployment does not undo changes that were already made.

SQL connections time out after 15 seconds. SQL queries time out after 600 seconds. WMI discovery calls time out after 30 seconds, and their failures are written to the log.

## Tooltip sources

The tooltips use wording from the Microsoft Learn pages below. The remaining text describes how this tool uses or displays that information. **None** means Microsoft Learn has no wording for that item; the tooltip describes this tool's own behavior.

| Tooltip | Microsoft Learn source |
|---|---|
| Discover | [Asset intelligence views](https://learn.microsoft.com/en-us/intune/configmgr/develop/core/understand/sqlviews/asset-intelligence-views-configuration-manager) |
| Cancel | None |
| One collection per app, all versions | [How to create collections](https://learn.microsoft.com/en-us/intune/configmgr/core/clients/manage/collections/create-collections) |
| One collection per version | [How to create collections](https://learn.microsoft.com/en-us/intune/configmgr/core/clients/manage/collections/create-collections) |
| Comparison for per-version collections; GridPreview: Comparison | None |
| All Systems | [How to create collections](https://learn.microsoft.com/en-us/intune/configmgr/core/clients/manage/collections/create-collections) |
| Inventory\.NET Runtimes | [Use the Configuration Manager console](https://learn.microsoft.com/en-us/intune/configmgr/core/servers/manage/admin-console)<br>[Manage collections](https://learn.microsoft.com/en-us/intune/configmgr/core/clients/manage/collections/manage-collections) |
| 7 | [How to create collections](https://learn.microsoft.com/en-us/intune/configmgr/core/clients/manage/collections/create-collections) |
| Dry run (do not create or change anything) | None |
| Preview | [How to create collections](https://learn.microsoft.com/en-us/intune/configmgr/core/clients/manage/collections/create-collections) |
| Create collections | [How to create collections](https://learn.microsoft.com/en-us/intune/configmgr/core/clients/manage/collections/create-collections) |
| Refresh rules | [How to create collections](https://learn.microsoft.com/en-us/intune/configmgr/core/clients/manage/collections/create-collections) |
| Export checked rows to removal JSON | None |
| 17:00 | [Deploy applications](https://learn.microsoft.com/en-us/intune/configmgr/apps/deploy-use/deploy-applications) |
| Deploy as Required install | [Deploy applications](https://learn.microsoft.com/en-us/intune/configmgr/apps/deploy-use/deploy-applications) |
| Select filtered; Header select-all check box | None |
| Select none | None |
| GridApps: Select | None |
| GridApps: ARP display name | [Asset intelligence views](https://learn.microsoft.com/en-us/intune/configmgr/develop/core/understand/sqlviews/asset-intelligence-views-configuration-manager) |
| GridApps: App | [Asset intelligence views](https://learn.microsoft.com/en-us/intune/configmgr/develop/core/understand/sqlviews/asset-intelligence-views-configuration-manager) |
| GridApps: Version | [Asset intelligence views](https://learn.microsoft.com/en-us/intune/configmgr/develop/core/understand/sqlviews/asset-intelligence-views-configuration-manager) |
| GridApps: Bitness | [Hardware inventory views](https://learn.microsoft.com/en-us/intune/configmgr/develop/core/understand/sqlviews/hardware-inventory-views-configuration-manager) |
| GridApps: Devices | [Asset intelligence views](https://learn.microsoft.com/en-us/intune/configmgr/develop/core/understand/sqlviews/asset-intelligence-views-configuration-manager) |
| GridPreview: Collection | [SMS_Collection server WMI class](https://learn.microsoft.com/en-us/intune/configmgr/develop/reference/core/clients/collections/sms_collection-server-wmi-class) |
| GridPreview: Status | None |
| GridPreview: Versions in rule | [How to create collections](https://learn.microsoft.com/en-us/intune/configmgr/core/clients/manage/collections/create-collections) |

## Not verified

This proof of concept has not been run on Windows, on Windows PowerShell 5.1, or against a ConfigMgr site. The non-UI logic was tested with mocks on Linux.

## Connection fields

Site code, SQL Server, database, and provider can be left blank. After the window appears, a background run fills the connection fields. Discover also fills a blank site code, SQL Server, or database before it queries. When site code, SQL Server, and database are all filled, the run skips connection discovery.

At startup, the background run imports the Configuration Manager module and logs how long the import took. It uses the site drive from the PowerShell session that launched the window, or the site drive created by importing the module. The site code is the drive name, and the provider is the drive root.

When there is no site drive, or the Provider field is blank for a later action, the window checks the provider environment variables, the ConfigMgr site drives, and the console's saved connection in the registry. If none is found and a SQL Server was entered, later actions use that SQL Server as the provider. Startup prefill does not use the SQL Server as the provider. The window never uses the local computer name as a fallback. If no provider is found, it logs a message asking for the SMS Provider and skips WMI discovery.

The site code comes from the current ConfigMgr site drive, the only site drive, `SUITE_CM_SITECODE` or `APP_PACKAGER_SITE`, the matching saved console connection in the registry, or WMI `SMS_ProviderLocation` on the SMS Provider.

The saved console connection is read in this order:

1. `HKCU:\Software\Microsoft\ConfigMgr10\AdminUI\MRU\<n>`, value `ServerName`, starting with the lowest number (`1` is the most recent connection). The matching `SiteCode` value is also used when no site drive is available. The older `Admin UI` path with a space is checked if this path has no connection.
2. `HKLM:\SOFTWARE\WOW6432Node\Microsoft\ConfigMgr10\AdminUI\Connection`, value `Server`.
3. `HKLM:\SOFTWARE\Microsoft\ConfigMgr10\AdminUI\Connection`, value `Server`.

The SQL Server and database come from `Get-CMSiteRole -RoleName 'SMS SQL Server'` when the site drive is available, or from WMI `SMS_SCI_SiteDefinition` (`SQLServerName`, `SQLDatabaseName`). If the database is still blank, `CM_<site code>` is used.

The target folder box holds only the subpath under a fixed read-only `DeviceCollection\` label (default `Inventory\.NET Runtimes`), so the root cannot be deleted by accident. Pasted paths starting with `DeviceCollection\`, `Device Collections\`, or `<SiteCode>:\` are accepted and stripped automatically. Full paths are always built internally as `"$($SiteCode):\DeviceCollection\<subpath>"`.

