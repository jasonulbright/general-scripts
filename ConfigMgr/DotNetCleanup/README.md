# DotNetCleanup

Four steps that find the Microsoft Windows Desktop Runtime versions installed in ConfigMgr, download those installers, create one application per version and bitness, and deploy selected applications as uninstall deployments to the matching device collections.

| File | Step |
|------|------|
| [Step1-Create-DotNetCollections.ps1](Step1-Create-DotNetCollections.ps1) | Creates a device collection for each distinct runtime name in inventory. |
| [Step2-Download-DotNetDesktopRuntimes.ps1](Step2-Download-DotNetDesktopRuntimes.ps1) | Finds the version and bitness of each runtime and downloads the installer. |
| [Step3-New-DotNetDesktopRuntimeApps.ps1](Step3-New-DotNetDesktopRuntimeApps.ps1) | Creates one ConfigMgr application per staged version and bitness and distributes its content. |
| [Step4-Deploy-DotNetUninstall.ps1](Step4-Deploy-DotNetUninstall.ps1) | Deploys selected applications as Required Uninstall deployments to the matching collections. |
| [Invoke-DotNetCleanup.ps1](Invoke-DotNetCleanup.ps1) | Runs steps 1 to 4 in order. Any step can be skipped. |
| [dotnet-removal.sample.json](dotnet-removal.sample.json) | Sample removal list for step 4. Copy it to `dotnet-removal.json` and edit it. |

Steps 1 and 2 were audited and corrected. The corrections are listed at the end of this file.

## Running from a share

The staged folder can live on a share instead of `C:\temp\dotnet`. Pass that folder as `-DestinationRoot`. Step 2 writes `catalog.json` and `cm-dotnet-targets.json` there. If the targets file is somewhere else, pass `-TargetsJsonPath`. Step 3 reads both files from `-DestinationRoot`, and `-TargetsJsonPath` if you give it. Step 4 reads `dotnet-removal.json` from `-DestinationRoot` unless you pass `-RemovalJsonPath`.

```powershell
.\Invoke-DotNetCleanup.ps1 -SiteCode MCM -SqlServer cm01 -DestinationRoot '\\server\share\dotnet' -FileServerPath '\\fileserver\sccm$' -DistributionPointGroupName 'All DPs' -WhatIf
```


## Site code and SQL Server

`-SiteCode`, `-SqlServer`, and `-DatabaseName` are optional. A blank value is discovered. The scripts do not prompt for them. If discovery fails, the script stops with a message that says which value to pass.

Site code, in this order:

1. `-SiteCode`
2. The current location, when it is a ConfigMgr site drive
3. The only ConfigMgr site drive in the session
4. `SUITE_CM_SITECODE` or `APP_PACKAGER_SITE`
5. The `SiteCode` saved by the ConfigMgr console in the registry, when the saved server matches the selected provider
6. WMI on the SMS Provider, `root\sms`, class `SMS_ProviderLocation`, preferring `ProviderForLocalSite`

SMS Provider, in this order:

1. `-ProviderMachineName`
2. `APP_PACKAGER_CM_PROVIDER` or `SUITE_CM_PROVIDER`
3. The root of the current ConfigMgr site drive, or of the only ConfigMgr site drive
4. The root of the site drive created by importing the Configuration Manager module from `SMS_ADMIN_UI_PATH`
5. The ConfigMgr console's saved connection in the registry
6. `-SqlServer`, only when it was passed (Steps 3 and 4)

The scripts never use the local computer name as a fallback. If no provider is found, the provider remains blank and the script warns that `-ProviderMachineName` is needed. WMI discovery is skipped when there is no provider.

The saved console connection is read in this order:

1. `HKCU:\Software\Microsoft\ConfigMgr10\AdminUI\MRU\<n>`, value `ServerName`, starting with the lowest number (`1` is the most recent connection). The matching `SiteCode` value is also used when no site drive is available. The older `Admin UI` path with a space is checked if this path has no connection.
2. `HKLM:\SOFTWARE\WOW6432Node\Microsoft\ConfigMgr10\AdminUI\Connection`, value `Server`.
3. `HKLM:\SOFTWARE\Microsoft\ConfigMgr10\AdminUI\Connection`, value `Server`.

SQL Server and database, in this order:

1. The values passed in
2. `Get-CMSiteRole -RoleName 'SMS SQL Server'` when the Configuration Manager module and the site drive are available
3. WMI on the provider, `root\sms\site_<site code>`, class `SMS_SCI_SiteDefinition`, properties `SQLServerName` and `SQLDatabaseName`
4. For the database only, `CM_<site code>`

The runner passes these values through only when they are supplied, so each step can discover a blank value.


## Step 1

Creates a collection named exactly `<ARP display name>` for each distinct `ARPDisplayName` whose product name matches `-NameFilter`, for example `Microsoft Windows Desktop Runtime - 10.0.12 (x64)`. Existing collections are skipped. The collections are moved to `-CollectionFolderPath`.

| Parameter | Default |
|-----------|---------|
| `-SiteCode` | discovered when omitted |
| `-SqlServer` | discovered when omitted |
| `-ProviderMachineName` | discovered when omitted; the SMS Provider used for WMI and for a new site drive |
| `-DatabaseName` | discovered when omitted; otherwise `CM_<site code>` |
| `-LimitingCollectionName` | `All Systems`; type the exact name. Step 1 looks up only this collection and stops if it does not exist |
| `-CollectionFolderPath` | `Inventory\.NET Runtimes` (relative to `DeviceCollection\`; full paths starting with `DeviceCollection\` or `Device Collections\` are also accepted) |
| `-RefreshDays` | 7 |
| `-NameFilter` | `Microsoft Windows Desktop Runtime - %` |

The console shows this folder as Device Collections. The site drive root is `DeviceCollection` (no space, no trailing s). Pass `-CollectionFolderPath` relative to that root (default `Inventory\.NET Runtimes`); a full path starting with `DeviceCollection\`, `Device Collections\`, or `<SiteCode>:\` is also accepted and normalized. Step 1 builds the path as `"$($SiteCode):\DeviceCollection\<subpath>"` and creates missing subfolders one level at a time.

The collections in the console may be under Device Collections > Applications > ARP > .NET, with limiting collection "Patching - All Workstations". Pass `-CollectionFolderPath` and `-LimitingCollectionName` to match that.

## Step 2

Queries the same inventory names, keeps versions whose major is in `-MajorVersions`, and downloads each Windows Desktop Runtime installer into `<DestinationRoot>\<version>-<bitness>\windowsdesktop-runtime-<version>-win-<arch>.exe`.

It writes:

- `cm-dotnet-targets.json`: `Channel`, `Major`, `Version`, `Bitness`, `ARPDisplayName`
- `catalog.json`: `Channel`, `Version`, `Bitness`, `FileName`, `SourceUrl`, `TargetPath`, `Downloaded`

| Parameter | Default |
|-----------|---------|
| `-SqlServer` | discovered when omitted |
| `-SiteCode` | discovered when omitted |
| `-ProviderMachineName` | discovered when omitted |
| `-DatabaseName` | discovered when omitted; otherwise `CM_<site code>` |
| `-NameFilter` | `Microsoft Windows Desktop Runtime - %` |
| `-MajorVersions` | 5, 6, 7, 8, 9, 10 |
| `-DestinationRoot` | `C:\temp\dotnet` |
| `-TargetsJsonPath` | `<DestinationRoot>\cm-dotnet-targets.json` |
| `-SkipDownload` | off |
| `-Overwrite` | off |

.NET 11 is not in the default major list. Add 11 to `-MajorVersions` to include it.

## Step 3

Creates one application per staged version and bitness, named `Microsoft Windows Desktop Runtime - <version> (<bitness>)`, then distributes its content with [Start-CMContentDistribution](https://learn.microsoft.com/en-us/powershell/module/configurationmanager/start-cmcontentdistribution?view=sccm-ps). Pass either `-DistributionPointGroupName` or `-DistributionPointName`. The script stops before making changes if neither is given, unless `-SkipDistribution` is used. It does not copy content or deploy.

An existing application is not changed. Its content is still distributed to the specified target, so a rerun distributes content that an earlier run did not. If ConfigMgr reports that the content was already targeted or already distributed, the script treats that as success. If distribution fails for another reason, the application is reported as failed and the script exits with 1. An existing application without a deployment type is reported as failed and is not distributed, unless `-SkipDistribution` is used. `-WhatIf` does not distribute content.

The deployment type uses App Packager's default content settings: `-ContentFallback $true` allows fallback to distribution points in the site default boundary group, and `-SlowNetworkDeploymentMode Download` downloads the content and runs it locally. The environment variables `APP_PACKAGER_DT_CONTENT_FALLBACK` (`Allow` or `Deny`) and `APP_PACKAGER_DT_SLOW_NETWORK_MODE` (`Download` or `DoNothing`) override these defaults, as in App Packager. The estimated runtime and the maximum allowed run time both default to 15 minutes. The estimated runtime cannot be greater than the maximum.

Install command: `"windowsdesktop-runtime-<version>-win-<arch>.exe" /install /quiet /norestart`

Uninstall command: `"windowsdesktop-runtime-<version>-win-<arch>.exe" /uninstall /quiet /norestart`

Detection is a folder-exists check:

- x64: `C:\Program Files\dotnet\shared\Microsoft.WindowsDesktop.App\<version>`, 64-bit
- x86: `C:\Program Files (x86)\dotnet\shared\Microsoft.WindowsDesktop.App\<version>`, 32-bit

| Parameter | Default |
|-----------|---------|
| `-SiteCode` | discovered when omitted |
| `-SqlServer` | used as the SMS Provider only when no provider name is found |
| `-ProviderMachineName` | discovered when omitted |
| `-DestinationRoot` | `C:\temp\dotnet` |
| `-TargetsJsonPath` | `<DestinationRoot>\cm-dotnet-targets.json` |
| `-FileServerPath` | `\\fileserver\sccm$` |
| `-MajorVersions` | 5, 6, 7, 8, 9, 10 |
| `-Comment` | empty |
| `-EstimatedRuntimeMins` | 15 |
| `-MaximumRuntimeMins` | 15 |
| `-DistributionPointGroupName` | empty; alias `-DPGroupName` |
| `-DistributionPointName` | empty |
| `-SkipDistribution` | off |
| `-LogPath` | empty |
| `-VerboseLog` | off |

`-FileServerPath` can be the folder that directly contains the `<version>-<bitness>` folders, or the file server root that contains `Applications\Microsoft\.NET Core\<version>-<bitness>`. If both contain those folders, the script stops.

## Step 4

Reads the removal JSON and selects ConfigMgr applications whose names match `Microsoft Windows Desktop Runtime - <version> (<bitness>)`.

Each rule can set `major`, `version`, and `bitness`. A rule matches when every field it sets matches. An application is selected when any include rule matches and no exclude rule matches. `include` must contain at least one rule.

The collection has the same name as the application, for example `Microsoft Windows Desktop Runtime - 10.0.12 (x64)`, which is what step 1 creates. The optional `-CollectionNamePrefix` is empty by default. Set it only for collections whose names start with a prefix.

Keep latest:

- `-KeepLatest` turns protection on.
- `-DoNotKeepLatest` turns it off.
- `-AskKeepLatest` asks `Keep latest version?` when neither of those is given.
- If none of them is given, protection is off and the script does not ask.

When protection is on, the newest application version of each major in `-ProtectedMajorVersions` (default 10 and 11), separately for x64 and x86, is not deployed for uninstall. "Newest" means the highest version among the matching applications in the site, not the newest release published by Microsoft.

The deployment is `-DeployAction Uninstall -DeployPurpose Required`, available now, deadline now, local time. Microsoft Learn says that when the deployment action is Uninstall, the deployment purpose is automatically Required.

An existing deployment of that application to that collection is skipped and left unchanged. If that existing deployment is an Install deployment, the script warns, because Learn says an existing deployment can reinstall the application. The script does not delete deployments.

Step 4 only creates deployments. It neither distributes content nor checks distribution. Step 3 distributes the content.

| Parameter | Default |
|-----------|---------|
| `-SiteCode` | discovered when omitted |
| `-SqlServer` | used as the SMS Provider only when no provider name is found |
| `-ProviderMachineName` | discovered when omitted |
| `-DestinationRoot` | `C:\temp\dotnet` |
| `-RemovalJsonPath` | `<DestinationRoot>\dotnet-removal.json` |
| `-CollectionNamePrefix` | empty |
| `-KeepLatest` | off |
| `-DoNotKeepLatest` | off |
| `-AskKeepLatest` | off |
| `-ProtectedMajorVersions` | 10, 11 |

## All-in-one runner

`Invoke-DotNetCleanup.ps1` runs the four step scripts in this folder, in order, and stops if a step fails. Skip a step with `-SkipStep1`, `-SkipStep2`, `-SkipStep3`, or `-SkipStep4`. `-WhatIf` is passed to each step that runs.

It accepts the shared parameters of the steps: `-SiteCode`, `-SqlServer`, `-DatabaseName`, `-LimitingCollectionName`, `-CollectionFolderPath`, `-RefreshDays`, `-NameFilter`, `-MajorVersions`, `-DestinationRoot`, `-TargetsJsonPath`, `-FileServerPath`, `-RemovalJsonPath`, `-CollectionNamePrefix`, `-KeepLatest`, `-DoNotKeepLatest`, `-AskKeepLatest`, `-ProtectedMajorVersions`, `-DistributionPointName`, `-DistributionPointGroupName`, `-SkipDistribution`, `-EstimatedRuntimeMins`, `-MaximumRuntimeMins`, `-SkipDownload`, and `-Overwrite`.

## Audit of steps 1 and 2

The copies that were checked had line breaks inside statements and strings. Those breaks stopped step 2 from parsing, and they changed values in step 1.

Step 1:

- `#Requires -Modules ConfigurationManager` stopped the script before its own module import when the module was not already loaded. It now requires PowerShell 5.1 only, and the script still imports the module from the console path.
- The folder path default was split across lines, so the name contained a line break. It is `Device Collections\Inventory\.NET Runtimes` again.
- The SQL connection string was split in the middle of `Integrated Security`.
- `Join-Path` for the ConfigurationManager module was split, so the module file name was not passed to `Join-Path`.
- `-ErrorAction` on `Get-CMDeviceCollection` was split from `SilentlyContinue`.
- Folder creation ignored `-WhatIf`. It now asks `ShouldProcess` first.
- One failed collection stopped the rest. Each collection is now caught, and the script prints a summary.

Step 2:

- The script did not parse. A comment, two `Set-Content` commands, and the download URL were split across lines.
- The SQL connection string was split in the middle of `Integrated Security`.
- `Join-Path` for the version folder was split, so `-ChildPath` had no value.
- The version pattern only accepted majors 5 through 10, so `-MajorVersions` could not include 11. The pattern now accepts any major, and `-MajorVersions` still decides which majors are kept. The default is still 5 through 10.
- `-TargetsJsonPath` defaulted to `C:\temp\dotnet\cm-dotnet-targets.json` even when `-DestinationRoot` was a share. When it is not given, it is now `<DestinationRoot>\cm-dotnet-targets.json`.
- Folder creation and the targets JSON were written even with `-WhatIf`. They now follow `ShouldProcess`.
- Windows PowerShell 5.1 writes a one-item list as an object, not an array. The JSON files are now always arrays.

Checked against Microsoft Learn:

- [New-CMDeviceCollection](https://learn.microsoft.com/en-us/powershell/module/configurationmanager/new-cmdevicecollection?view=sccm-ps)
- [Add-CMDeviceCollectionQueryMembershipRule](https://learn.microsoft.com/en-us/powershell/module/configurationmanager/add-cmdevicecollectionquerymembershiprule?view=sccm-ps)
- [New-CMSchedule](https://learn.microsoft.com/en-us/powershell/module/configurationmanager/new-cmschedule?view=sccm-ps)
- [Move-CMObject](https://learn.microsoft.com/en-us/powershell/module/configurationmanager/move-cmobject?view=sccm-ps)
- [Get-CMDeviceCollection](https://learn.microsoft.com/en-us/powershell/module/configurationmanager/get-cmdevicecollection?view=sccm-ps)
- [New-CMApplicationDeployment](https://learn.microsoft.com/en-us/powershell/module/configurationmanager/new-cmapplicationdeployment?view=sccm-ps)
- [Uninstall applications](https://learn.microsoft.com/en-us/intune/configmgr/apps/deploy-use/uninstall-applications)
- [Asset intelligence views](https://learn.microsoft.com/en-us/intune/configmgr/develop/core/understand/sqlviews/asset-intelligence-views-configuration-manager), which lists `v_GS_INSTALLED_SOFTWARE`
- [SMS_InstalledSoftware](https://learn.microsoft.com/en-us/intune/configmgr/develop/reference/core/clients/client-classes/sms_installedsoftware-client-wmi-class), which lists `ARPDisplayName`

The scripts were not run against a ConfigMgr site or Windows PowerShell 5.1.

## Folder path, prompts, and PowerShell 5.1 audit

- Step 1 and the runner used `Device Collections` as the folder root. The site drive folder is `DeviceCollection`. The default is now `DeviceCollection\Inventory\.NET Runtimes`.
- Site drive paths are built as `"$($SiteCode):\"`, including `Set-Location` and `Move-CMObject -FolderPath`. The earlier site-drive variable assignment was removed.
- Step 1 prompted for `-SiteCode`, and Step 2 prompted for `-SqlServer`, because those parameters were mandatory. They are optional now and are discovered as described above.
- File paths are read and written through `FileSystem::` or without `Join-Path`, so a session that is on the site drive can still use a local or UNC folder.

## Query scope and timeouts

- Step 1 and the GUI never list all collections. They check only the planned collection names and the one limiting collection.
- Step 3 looks up each application by its exact name.
- Step 4 reads only applications whose names start with `Microsoft Windows Desktop Runtime - `, using `-Fast`, and looks up each target collection and deployment by name.
- Steps 1 and 2 set a SQL connect timeout of 15 seconds and a command timeout of 600 seconds, and print the query duration.
- WMI discovery calls in Steps 1 to 4 time out after 30 seconds and print a warning if they fail.
