# Changelog

All notable changes to General Scripts are documented in this file.

## [Unreleased]

### Added
- **ConfigMgr/CollectionAuditorGUI/** -- Added a filterable flag and collection details for device and user collections with query membership rules and Manual refresh type. Placed shorter sidebar filters in pairs to keep the sidebar height unchanged.
- **ConfigMgr/CollectionAuditorGUI/** -- Added a filterable flag and collection details for device and user collections with scheduled full updates and no query, include, or exclude membership rules, and added **Remove scheduled updates** for checked flagged collections.
- **ConfigMgr/CollectionAuditorGUI/** -- Replaced the collection type dropdown with **Device collections** and **User collections** checkboxes, and added **Remove incremental updates** for checked device collections.
- **ConfigMgr/CollectionAuditorGUI/** -- Added an optional Mass Delete checkbox, off by default, to remove collections being deleted from the include and exclude membership rules of collections outside the delete plan.
- **ConfigMgr/CollectionAuditorGUI/** -- proof of concept. A WPF window audits ConfigMgr collections via read-only SQL (`v_Collection`, `v_CollectionRuleQuery`, `v_DeploymentSummary`, `vSMS_CollectionDependencies`, `vRBAC_Permissions`/`V_CategoryPermissions` + `v_Admins`, and `vSMS_Folders`/`vFolderMembers`), displays audit flags and the incremental-collection total against Microsoft's 200-collection guidance, shows details per collection, exports audit and delete plans to CSV, and deletes selected collections in dependency order using `Remove-CMCollectionFromAdministrativeUser` and `Remove-CMCollection` with WhatIf mode, confirmation, and retry rounds.
- **ConfigMgr/CollectionCreatorGUI/** -- proof of concept. A WPF window discovers installed software by ARP display name and version, with a device count, and creates one device collection per app or one per version. Per-version collections can use EQ, LT or GT. LT and GT rules list the discovered versions that satisfy the comparison as numbers. The window previews the name and WQL, can refresh an LT or GT rule, exports checked rows to the DotNetCleanup removal JSON, and can deploy a matching application as a Required install to an LT collection.
- **ConfigMgr/DotNetCleanup/** -- four steps and a runner for Microsoft Windows Desktop Runtime cleanup. Step 1 creates a device collection for each installed runtime. Step 2 downloads the installers. Step 3 creates one application per version and bitness. Step 4 deploys selected applications as Required Uninstall deployments to the matching collections, with a removal JSON and an optional keep-latest protection for the newest .NET 10 and 11 releases of each bitness. Steps 1 and 2 were corrected after an audit.
- **Dev/PSFuse/** -- an experiment. PSFuse combines a PowerShell pipeline into one compiled C# loop and runs the stock engine when it cannot. The folder has the source, 93 tests, the benchmark suite, 10 graphs and 7 example scripts.

### Changed
- **ConfigMgr/CollectionAuditorGUI/**, **ConfigMgr/CollectionCreatorGUI/** -- Renamed user-facing dry run wording to PowerShell **WhatIf** terminology in controls, tooltips, previews, statuses, logs, and documentation.
- **ConfigMgr/CollectionAuditorGUI/** -- Renamed the **Mass Delete** sidebar section to **Actions** and moved **Remove incremental updates** and **Remove scheduled updates** into it. Removed the separate incremental and scheduled update sections, relabeled the Dry run checkbox, and updated the action tooltips.
- **ConfigMgr/CollectionAuditorGUI/** -- Added horizontal scrolling to all grids, widened columns to fit their headers and content, and kept the selection checkbox and Name columns frozen in the main grid. The summary banner and sidebar controls wrap on smaller windows, and the main window and preview dialogs adjust to the available screen area.
- **ConfigMgr/CollectionAuditorGUI/**, **ConfigMgr/CollectionCreatorGUI/** -- Text filters now apply 350 ms after typing stops. Enter applies the filter immediately, as does Clear Filters in CollectionAuditorGUI.
- **ConfigMgr/CollectionAuditorGUI/** -- Added a SQL sources section to the README listing each SQL object and the columns read, with the collection view join and an SSMS query for checking a site.
- **ConfigMgr/CollectionAuditorGUI/**, **ConfigMgr/CollectionCreatorGUI/** -- Removed disclaimers from tooltips and simplified the Cleanup candidate tooltip to state only its rule.
- **ConfigMgr/CollectionAuditorGUI/**, **ConfigMgr/CollectionCreatorGUI/** -- Added tooltips based on Microsoft Learn wording, recorded their sources in the READMEs, and renamed audit flags, filters, and refresh types to use Configuration Manager terminology. `Orphaned` is now `Cleanup candidate`.
- **ConfigMgr/CollectionAuditorGUI/** -- Fixed the audit stopping when `v_Collections` uses numeric collection IDs. The tool now detects how to join it to `v_Collection`, displays string collection IDs, and marks collections with partially missing data as Unknown instead of stopping.
- **ConfigMgr/CollectionAuditorGUI/** -- Checks SQL objects and columns at connect time and reads documented views first: `v_Collections` for limiting collections, built-in status and times, `v_CollectionSettings`, `v_ServiceWindow` maintenance windows (shown in details and delete-plan warnings), and documented security views for admin scopes and roles. Reads include and exclude membership rules from undocumented `vSMS_CollectionDependencies` or `Collection_Rules`, and uses Configuration Manager terminology in the UI and logs.
- **ConfigMgr/CollectionCreatorGUI/** -- Bound the apps and preview grids to typed CLR row classes (`INotifyPropertyChanged`) and script-scoped filter state so sorting by column headers no longer blanks rows and Discover can be rerun repeatedly with unchanged fields. Added a tri-state Select All / None checkbox in the top-left column header (also included in `CollectionAuditorGUI`).
- **ConfigMgr/CollectionCreatorGUI/** and **ConfigMgr/DotNetCleanup/** -- CollectionCreatorGUI now shows a fixed read-only `DeviceCollection\` label in front of the target folder box so the user enters only the subpath (default `Inventory\.NET Runtimes`). DotNetCleanup Step 1 and the runner also default `-CollectionFolderPath` to `Inventory\.NET Runtimes` relative to `DeviceCollection`, while still accepting and stripping pasted full paths.
- **ConfigMgr/CollectionCreatorGUI/** and **ConfigMgr/DotNetCleanup/** -- GUI startup prefill imports the Configuration Manager module in the background and uses the site drive it creates. The GUI and Steps 1 to 4 read the console's saved connection from the registry when needed and no longer fall back to the local computer name as the SMS Provider.
- **ConfigMgr/CollectionCreatorGUI/** -- Discover uses SQL only and no longer lists device collections. The limiting collection is a text field. Progress is shown and saved while a run is active, startup discovery runs in the background, and a Cancel button stops a run. SQL and WMI timeouts are set explicitly.
- **ConfigMgr/DotNetCleanup/** -- Step 4 reads only Microsoft Windows Desktop Runtime applications. Steps 1 and 2 set SQL timeouts and print query durations. WMI discovery failures are shown as warnings. Removed a redundant `ProviderMachineName` alias that caused an error when Steps 1 to 4 were given that parameter.
- **ConfigMgr/DotNetCleanup/** -- Step 1 now names each collection exactly like the application, without the `SW - ` prefix, and Step 4 matches that name by default. Step 3 distributes each application's content right after creating it, to one distribution point (`-DistributionPointName`) or one distribution point group (`-DistributionPointGroupName`), unless `-SkipDistribution` is used. The default maximum allowed run time is now 15 minutes; the estimated runtime remains 15 minutes. Step 4 no longer distributes content. The runner passes the new Step 3 parameters through. Step 1 and the runner now use the site-drive folder `DeviceCollection`, and site drive paths are built as `"$($SiteCode):\"`. `-SiteCode`, `-SqlServer`, and `-DatabaseName` are optional and are discovered when blank, in the steps, the runner, and CollectionCreatorGUI.

## [1.0.25] - 2026-12-15

### Added
- **Windows/Repair/ClientHealth/** -- a Disk Space check. A drive passes with at least 40 GB free (the space a feature update needs) and at least 20% free; it fails when either is missed. It checks the Windows drive (`Drives = 'All'` for every fixed drive) and reports only.

## [1.0.24] - 2026-12-14

### Changed
- **ConfigMgr/CollectionAuditorGUI/**, **ConfigMgr/CollectionCreatorGUI/** -- Renamed user-facing dry run wording to PowerShell **WhatIf** terminology in controls, tooltips, previews, statuses, logs, and documentation.
- The folders are now sorted into `ConfigMgr/`, `Windows/`, `Software/`, `Dev/` and `Tools/`. Links and paths to the old folders stop working. Older entries below use the old paths.
  - `MECM/` -> `ConfigMgr/`: `AppVersionUpgrade/` -> `Applications/VersionUpgrade/`, the bulk scripts -> `Deployments/`, `CI-CB/` -> `Baselines/`, `cachebaseline/` -> `Baselines/Maintenance/CCM-Cache-Cleanup/`, `WinPE/OSD-ComputerSetup/` -> `OSD/`, `client-check/` and `Set-MECMManagementPoint.ps1` -> `Client/`, `WinReset/` -> `Reset/`, `Scanner-Inventory/` -> `Inventory/`.
  - `WindowsRepair/` -> `Windows/Repair/`, `Drivers/` -> `Windows/Drivers/`, `Registry/` -> `Windows/Registry/`.
  - `AppUpdates/` -> `Software/Update/`, `SSMS/` -> `Software/Update/Update-SSMS/`, `Uninstall/` -> `Software/Uninstall/`, `WindowsInstaller/MsiRepairKit/` -> `Software/MsiRepair/`, `native-installers/` -> `Software/Metadata/`.
  - `CodeQuality/`, `DotNet/` -> `Dev/`. `ElevatedLauncher/`, `Filesystem/`, `HyperV/`, `Office/`, `Teams/` -> `Tools/`.

### Fixed
- **Applications/VersionUpgrade/** -- the confirmation to create a collection or a deployment now names the site server.

### Removed
- The second copy of `Export-MECMCredential.ps1`. The copy in `ConfigMgr/OSD/` stays.

## [1.0.23] - 2026-12-14

### Added
- **WindowsInstaller/MsiRepairKit/** -- captures a known-good MSI application (Windows Installer registry data and the full source packages, including Burn bundles and multi-MSI suites) into a repair folder with `Repair-Install.ps1` and `Repair-Remove.ps1`. The repair scripts check the version and patch level, back up and restore the registry data, set the kit as the source and run `msiexec /fvomus` (then `/x` for remove).
- **AppUpdates/Update-AdobeApps/** -- updates the applications that Adobe Creative Cloud installed (Photoshop, Acrobat and the others) with Adobe Remote Update Manager.
- **WindowsRepair/** -- nine check and repair scripts for Windows clients and servers. Each runs on this computer (ConfigMgr script, package program, task sequence step under SYSTEM) or on remote computers with `-ComputerName` (short name, NetBIOS name, FQDN, IP; WinRM). One result object for each computer, a CMTrace log on each target, `-WhatIf` on every change, and common exit codes (0, 1, 2, 3, 4, 3010).
  - **Get-PendingRebootStatus.ps1** -- read-only pending restart report with the reasons.
  - **Repair-RegistryPol.ps1** -- full `Registry.pol` parse; backup and rebuild of a corrupt file.
  - **Reset-WindowsUpdateComponents.ps1** -- Windows Update client reset; optional default service security.
  - **Repair-WmiRepository.ps1** -- verify, backup, salvage; optional DLL registration and MOF compile, reset and ConfigMgr client repair.
  - **Repair-ComponentStore.ps1** -- DISM `/RestoreHealth` with a WIM, ESD, ISO or folder source, then SFC with the result from `CBS.log`.
  - **Repair-DomainSecureChannel.ps1** -- secure channel check; `-Repair` resets it.
  - **Find-OrphanedInstallerFiles.ps1** -- unused `.msi` and `.msp` files and missing packages in `%windir%\Installer`; `-MoveTo` and `-RestoreFrom`, never deletes.
  - **Find-UnquotedExecutablePath.ps1** -- unquoted program paths with spaces (CWE-428) and missing programs in services, tasks, Uninstall strings, class commands, Run keys and Active Setup; `-Fix` with a JSON backup and `-RestoreFrom`.
  - **Repair-TimeSync.ps1** -- time difference check and W32Time source for the role of the computer.
- **WindowsRepair/ClientHealth/** (proof of concept) -- runs the checks on many computers and repairs the rows that you select. Targets: names or FQDNs, a TXT or CSV list, an AD group (nested groups included) or an OU (child OUs included); ActiveDirectory module or ADSI; optional alternate credential. One WinRM connection test, then each check in check mode; one row for each computer with one column for each check (Pass or Fail); repair of every finding on the ticked computers, with `-WhatIf` and a check after the repair; CSV, HTML and JSON reports. `Invoke-ClientHealth.ps1` (command line, `-Grid` with Out-GridView) and `Start-ClientHealthGui.ps1` (WPF window). Drop-in checks: a script that follows the common contract, a `.psd1` definition or a `.check.ps1` script-block check in the `Checks` folder adds a check and a column. Checks for the ConfigMgr client cache (count, size, free space; clear removable content), Microsoft Policy Platform (registration, cached package, services, WMI namespace and classes; MSI repair and MOF compile) and Visual C++ runtimes (several versions inside one major version, ARP, Windows Installer and DLL versions that differ; report only).
- **MECM/CI-CB/Maintenance/User-Profile-Cleanup/Invoke-UserProfileCleanupRemote.ps1** -- runs the profile cleanup on remote computers through WinRM (copies the two files, runs them, removes them). Report-only by default; `-Remove` to remove.
- **SSMS/Update-SSMS.ps1** -- silently updates installed SSMS 21 and 22 instances when the installer (offline layout or `vs_SSMS.exe`) is newer. Before the update it makes sure `HKLM\SOFTWARE\Policies\Microsoft\VisualStudio\Setup\RemoveOos` is `1` and sets the per-instance update settings `--removeOos true --includeRecommended true` with `modifySettings`. Runs `vs_SSMS.exe update --quiet --wait --norestart --removeOos true`, checks the version afterward, logs to `%windir%\Logs\Update-SSMS.log` and returns 0, 3010 or the installer exit code.
- **Uninstall/Uninstall-Application.ps1** -- finds an application in Add or Remove Programs by name, version (exact, wildcard or a range) and publisher, and uninstalls it silently. Reads the machine entries (64-bit and 32-bit) and the user entries. Windows Installer: `msiexec.exe /x {ProductCode} /qn /norestart REBOOT=ReallySuppress` with a verbose log. EXE: the QuietUninstallString, or the UninstallString with the silent switches of the detected installer (Inno Setup, NSIS, WiX Burn, InstallShield, Squirrel). `-Arguments` with `-ArgumentMode Append` or `Replace`. Waits for all child processes, checks that the entry is gone, and returns 0, 1641, 3010 or a documented error code. `-ListOnly`, `-WhatIf` and `-All`.

## [1.0.22] - 2026-12-08

### Added
- **MECM/AppVersionUpgrade/Start-AppVersionUpgrade.ps1** (part 4) -- classic WPF window that wraps parts 1 to 3: Scan, tick the applications, Create collections, Deploy. One confirmation per action for the ticked rows, background runspace, a log of collection names, queries, IDs and deployment IDs, saved settings.
- **MECM/AppVersionUpgrade/New-AppVersionCollections.ps1** and **MECM/AppVersionUpgrade/New-AppVersionDeployments.ps1** -- new `-ApplicationName` (exact names) and `-Force` (no prompt) parameters, used by the window.
- **MECM/AppVersionUpgrade/New-AppVersionCollections.ps1** (part 2) -- creates the device collection `<Application> - LT <DisplayVersion>` for every application that has installs below its deployed version, from the JSON of the report. Uses the report's WQL query rule(s), periodic refresh with a 7-day schedule and no incremental updates, a required limiting collection (name or ID), and a Yes / No / Yes to All / Cancel prompt. Writes the name, query and collection ID of each collection to the console, a JSON file and a CSV file.
- **MECM/AppVersionUpgrade/New-AppVersionDeployments.ps1** (part 3) -- creates an install deployment of each application to its `LT` collection, from the JSON of part 2. Required (7-day deadline) or Available, notification and maintenance window options, optional content distribution to a DP group, checks for the application, version, collection and existing deployments, and a Yes / No / Yes to All / Cancel prompt.
- **MECM/AppVersionUpgrade/Get-AppDeploymentVersionReport.ps1** (part 1) -- read-only, standalone report. Reads the deployed applications from the SMS Provider and the Add or Remove Programs inventory from the site database, matches them (MSI product code, then normalized name, optional `-NameMapPath` and `-LooseMatch`), and reports the lowest and highest installed version, the installs below the deployed version, the deployment type data for a new deployment, the existing deployments and a WQL query for the devices below the deployed version. `-OutputPath` writes CSV and JSON.

## [1.0.21] - 2026-12-05

### Fixed
- The ConfigMgr scripts under **MECM/** run when the console saved one site twice.
- The ConfigMgr scripts under **MECM/** act only on the server you name. A site drive that names another server is replaced.
- The confirmation questions name the server.
- The ConfigMgr scripts put back a site drive that they replaced, with its credential, and warn with both server names.
- The ConfigMgr scripts take only a three-character site code.
- The ConfigMgr scripts change nothing when the server is connected to another site.
- The ConfigMgr scripts remove a site drive that they made when they end.
- The ConfigMgr scripts keep a drive for the short or full form of the server name when confirmed.
- A script returns to your location only when your site drive is back.
- The question of **remove-appdeployments.ps1** names the application.

## [1.0.20] - 2026-12-01

### Added
- **Teams/New-TeamsChatRoom/** -- **Add from list...** paste/import panel (and Browse `.txt`) resolves bare SAM names, `DOMAIN\user`, email/UPN, or GUID lines through RSAT `Get-ADUser`, optionally fills Entra object ids via Graph when connected, merges into the picker, and persists `users.json`. JSON entries may omit `id` when `upn`/`samAccountName` is present; Graph binds by UPN in that case. README includes GUI mocks (`gui-mock.jpg`, `add-from-list-mock.jpg`).

## [1.0.19] - 2026-12-01

### Changed
- **ConfigMgr/CollectionAuditorGUI/**, **ConfigMgr/CollectionCreatorGUI/** -- Renamed user-facing dry run wording to PowerShell **WhatIf** terminology in controls, tooltips, previews, statuses, logs, and documentation.
- **Teams/New-TeamsChatRoom/** -- auto-installs missing `Microsoft.Graph.Authentication`, `Microsoft.Graph.Teams`, and `MicrosoftTeams` from PSGallery on Connect (`-SkipModuleInstall` to opt out). Tries Graph first, then falls back to `New-Team` / `Add-TeamUser`. Trimmed delegated scopes to `User.Read`, `Chat.Create`, `Team.Create` (no admin consent by default). README documents standard-user consent vs tenant policy.

## [1.0.18] - 2026-12-01

### Added
- **Teams/New-TeamsChatRoom/** -- WinForms GUI to create Microsoft Teams chat rooms from a custom JSON user list (Entra object IDs). Empty room creates a private Team with only you as owner (`New-MgTeam`); invite mode creates a named group chat and adds the checked users (`New-MgChat`). Searchable multi-select picker, optional RSAT ActiveDirectory name/UPN enrichment, sample `users.sample.json`, and README covering Graph modules, delegated scopes, and JSON shape.

## [1.0.17] - 2026-11-25

### Added
- A `README.md` in every folder except `.github` that lists the subfolders and files and says what each one is for. The CI-CB control folders have a generated README with the registry surface, the scope and the usage. The root README has a layout table.

## [1.0.16] - 2026-11-25

### Added
- **MECM/CI-CB/Maintenance/User-Profile-Cleanup/** -- profile cleanup for ConfigMgr in three forms that share one engine: (1) a CI + baseline builder, (2) a package + program builder for a recurring deployment, (3) the same package as a task sequence Run Command Line step (`Invoke-UserProfileCleanup.ps1` runner, exit codes 0/1/2, starts 64-bit PowerShell from a 32-bit program). Each builder asks for the day count (30, 60, 90, ...) and puts it in the object names. Removes profiles unused for N days (folder, `NTUSER.DAT` hive, `ProfileList` registration) through the profile service, plus orphaned `ProfileList` keys (including `.bak`), orphaned `ProfileGuid` keys and orphaned profile folders. Profile age comes from the profile-service registry timestamps (Microsoft Learn method); loaded profiles, the built-in Administrator, well-known accounts and non-user SIDs are never touched. Supports account include/exclude patterns, `-DetectOnly`, `-ScriptOnly` / `-StageOnly`.

## [1.0.15] - 2026-11-12

### Added
- **MECM/Collections/New-ScannerCollections.ps1** -- guided scanner collection builder. Discovers distinct scanner device names in hardware inventory (`SMS_G_System_PNP_DEVICE_DRIVER`) with device counts, prompts yes / no / edit / all / quit per model, confirms the plan, then creates a "Scanners: All" parent and one query collection per chosen model. Skips existing collections, daily full refresh without incremental. `-Discover` lists only, `-All` runs unattended, optional `-UseClassGuid` for the Imaging class once Class Guid is inventoried.

## [1.0.14] - 2026-11-12

### Added
- **MECM/Scanner-Inventory/** -- `Get-ConnectedScanners.ps1` (ConfigMgr Run Scripts) inventories present scanners from `Win32_PnPEntity`: every Imaging-class device plus driverless (problem code 28) Fujitsu / Canon / Lexmark / Ricoh devices, tagged by vendor, emitted as compact JSON capped below the 4 KB Run Scripts limit. README adds CMPivot queries against `PNPDEVICEDRIVER` and the known blind spots (powered-off scanners, network TWAIN, offline clients).

## [1.0.13] - 2026-09-15

### Added
- Add a drag-and-drop tool that signs Excel VBA macros with your code-signing certificate

## [1.0.12] - 2026-06-18

### Added
- **MECM/CI-CB/Configuration/Acrobat-AllToolsPane-Fix/** -- temporary Adobe-supplied workaround for the Acrobat bug where the All Tools pane disappears / goes empty on Edit PDF (`HKLM\SOFTWARE\Policies\Adobe\Adobe Acrobat\DC\FeatureLockDown\bGenCoverPagesLabelStrings = 1`). Native registry CI/baseline; requires Acrobat + host restart. Retire once Adobe ships the permanent patch.

## [1.0.11] - 2026-06-18

### Added
- **MECM/CI-CB/Configuration/DeliveryOptimization-DownloadMode/** -- enforces Delivery Optimization `DODownloadMode` per OS class: clients = 0 (HTTP, no peering), servers = 99 (HTTP, no peering, no DO cloud). Builds one CI + baseline per class, deployed to separate collections (a single value rule can't branch by OS).
- **MECM/CI-CB/Hardening/** -- five native baseline builders: WDigest credential caching off (`UseLogonCredential=0`), LSA Protection (`RunAsPPL=1`, reboot to engage), NTLMv2-only (`LmCompatibilityLevel=5`), SMB signing required client+server (`RequireSecuritySignature=1`), anonymous-enumeration restrictions (`RestrictAnonymous`/`RestrictAnonymousSAM`/`EveryoneIncludesAnonymous`).
- **MECM/CI-CB/Compliance/** -- five native baseline builders: UAC remote restriction (`LocalAccountTokenFilterPolicy=0`), Windows Installer AlwaysInstallElevated off (`AlwaysInstallElevated=0`), PowerShell script block logging (`EnableScriptBlockLogging=1`, event 4104), Autorun/Autoplay off (`NoDriveTypeAutoRun=255`), RDP NLA + TLS required (`UserAuthentication=1`, `SecurityLayer=2`).
- **MECM/Collections/New-OSClassCollections.ps1** -- "Devices: Windows Clients" (ProductType 1) + "Devices: Windows Servers" (ProductType 2/3) query collections; deploy targets for per-OS-class baselines.
- **MECM/Collections/New-WindowsDevicesCollection.ps1** -- "All Windows Devices" query collection; universal deploy target for the fleet-wide hardening / compliance baselines.

## [1.0.10] - 2026-05-30

### Added
- **MECM/CI-CB/** -- MECM Configuration Item / Baseline builders using native `Add-CMComplianceSettingRegistryKeyValue` (inline value-rule attachment), grouped under Compliance / Hardening / CVE-Remediation folders. Each control folder carries a `metadata.psd1` describing its reg surface, OS scope, and the CI/CB it produces.
- **MECM/CI-CB/CVE-Remediation/Intel-SpecExec-Mitigations/New-IntelSpecExecBaseline.ps1** -- bundled Intel speculative-execution mitigation CI/CB in HT-enabled and HT-disabled variants, covering 12 CVEs (Spectre v2, Meltdown, SSBD, L1TF, MDS family, TAA, SRBDS, BHI) through the `FeatureSettingsOverride` / `FeatureSettingsOverrideMask` DWORDs.
- **MECM/CI-CB/Compliance/SMBv1-Disable/**, **Compliance/TLS-Legacy-Disable/**, **Hardening/LLMNR-Disable/** -- native baseline builders for SMBv1 server disable, legacy TLS/SSL disable + TLS 1.2 enable + .NET strong crypto, and LLMNR disable. These supersede the earlier script-based builders whose rules never attached (false Compliant); rules now attach inline.
- **MECM/Collections/New-HTBasedCollections.ps1** -- creates HT-Enabled / HT-Disabled query collections (WQL against `SMS_G_System_PROCESSOR`) to target the bundled spec-exec baselines by Hyper-Threading state.
- **MECM/WinPE/OSD-ComputerSetup/Gather-ADOUandHostname.ps1** -- pre-WinPE OSD refresh step that captures the current hostname and AD OU into the `OSDComputerName` / `OSDDomainOUName` task-sequence variables so a rebuilt machine keeps its identity and OU placement.
- **native-installers/** -- ten read-only metadata extractors for Windows installer formats (nuspec/nupkg, intunewin, msix/appx, msixbundle, PSADT, Squirrel, MSI properties + summary info, MSP, WiX Burn). Native-only: PowerShell + .NET BCL + documented Windows COM, no bundled DLLs, no third-party modules, no external tools.
- **Registry/New-SpecExecBitmask.ps1** -- WPF helper that builds the `FeatureSettingsOverride` / `FeatureSettingsOverrideMask` bitmask from checkbox-selected mitigations (Intel bundle, BHI, AMD Branch Type Confusion, AMD Inception) and HT state, then writes a small remediation `.ps1`. Bit values per KB4072698 / KB4073119.
- **CodeQuality/Fix-PsClosures.py** -- rewrites bare scriptblock closures to append `.GetNewClosure()` where a captured variable would otherwise go stale. Idempotent; edits applied end-to-start so offsets stay valid.
- **CodeQuality/Fix-WpfButtonCasing.py** -- inserts `Controls:ControlsHelper.ContentCharacterCasing="Normal"` on WPF `<Button>` elements. Idempotent.

## [1.0.9] - 2026-04-20

### Added
- **CodeQuality/Find-EmptyCatchBlocks.ps1** -- AST-based finder for empty `catch {}` blocks across `.ps1` / `.psm1` files; useful for auditing error-handling coverage in a module or script tree.
- **CodeQuality/Test-ScriptSyntax.ps1** -- AST parse-error checker across a path; returns exit code 1 when any script fails to parse. Drop-in pre-commit / CI gate.
- **DotNet/Get-AssemblyInfo.ps1** -- Reflection-based .NET DLL inspector. Enumerates all public types with their declared properties, methods (excluding property accessors), and custom attributes. Useful when decompiling or retargeting a vendored library.
- **Registry/Search-ARPEntries.ps1** -- Searches HKLM Uninstall (both bitnesses) and HKCR Installer\Products by DisplayName, version, and Publisher with AND-matched wildcard logic. Complements Remove-AppRegistryEntries for read-only discovery.
- **MECM/deploy-allapps.ps1** -- Creates a Required Install deployment for every CM application against a target collection. Lab / first-pass testing helper; refuses broad collections by design.
- **MECM/deploy-undeployedapps.ps1** -- Required Install deployment only for apps that currently have no deployment anywhere; gap-filler pass. Idempotent, safe to re-run.
- **MECM/distribute-allcontent.ps1** -- Distributes content for every CM application to a DP group; treats "already targeted" as a non-error. Optional -NamePattern filter.
- **MECM/remove-allapps.ps1** -- Bulk-removes every CM application in the site; refuses if any application still has a deployment (pair with remove-alldeployments).
- **MECM/remove-alldeployments.ps1** -- Removes every application deployment across the site, regardless of target collection. Destructive; intended for lab resets.
- **MECM/remove-deploymentsbypattern.ps1** -- Removes every deployment of pattern-matched apps on a target collection without recreating any new deployment. For clearing conflicts mid-test.
- **MECM/set-availabledeployment.ps1** -- Switches pattern-matched apps from any existing deployment to a Required-less Available deployment on a collection. Built around the M365 ODT / Click-to-Run variant case.
- **MECM/switch-deploymentstouninstall.ps1** -- Converts every Install deployment on a collection to an Uninstall deployment, with a -KeepInstalledPattern regex for excluding system dependencies (VC++, WebView2, runtimes).

### Fixed
- Stripped em-dashes and en-dashes from 7 `.ps1` files (`Filesystem/ConvertTo-Icon.ps1` plus 6 new MECM helpers). PowerShell's parser is fine with them in comments, but downstream consumers (extraction, logging) and our house style disallow non-ASCII dashes in scripts.

## [1.0.8] - 2026-04-20

### Added
- **MECM/client-check/** -- end-user self-service diagnostic tool that generates a single self-contained HTML report for support triage when a user cannot install something from Software Center. Gathers OS, uptime, disks (system drive shown as "X GB free of Y GB"), network adapters with MAC + IPv4/IPv6, computer distinguishedName via ADSISearcher plus `dsregcmd /status` Entra state, Registry.pol signature health (PReg v1 check for both Machine and User scope), pending-reboot state (CBS, WU-AU, pending file rename, CCM client SDK), installed applications from HKLM 64-bit, HKLM 32-bit, and HKCU (SystemComponent=1 excluded), MECM client version, site code, MP, last policy eval / HWInv / SWInv, and the last 20 errors and warnings from 25+ CCM client logs plus the SCClient user log from %TEMP%. Time-filtered to a 24-hour window by default (-HoursBack to override), reads both `.log` and rolled `.lo_` companion, uses FileShare.ReadWrite to coexist with CcmExec. When elevated, also pulls Application + System event log events. Big red banner at the top of the report when a reboot is pending, amber when uptime exceeds 24 hours. Launches in Edge. Writes `C:\temp\<user>_<host>_<timestamp>.html`.

## [1.0.6] - 2026-03-29

### Added
- **HyperV/Watch-VMLog.ps1** -- tail a log file inside a Hyper-V VM via PowerShell Direct with color-coded ERROR/WARNING output
- **HyperV/Get-VMLogInventory.ps1** -- discover running processes and log files across common paths inside a Hyper-V VM
- **Drivers/Remove-DriverStoreEntries.ps1** -- remove stubborn drivers from the Windows driver store by regex pattern with FileRepository cleanup and -WhatIf support
- **Filesystem/ConvertTo-Icon.ps1** -- convert PNG/JPG/BMP to multi-size .ico (256/48/32/16px), supports CLI and drag-and-drop GUI

## [1.0.2] - 2026-03-24

### Added
- **rename-extensions.ps1**: `-Archive` switch that creates a `.zip` of the target folder after renaming extensions. Streamlines the rename-zip-email workflow into a single command.
- **MECM/cachebaseline/**: Automated CCM cache cleanup solution using an MECM Configuration Baseline.
  - Discovery script reports non-persistent cache size in MB
  - Remediation script clears non-persistent cache elements (preserves content flagged "Persist in client cache")
  - `New-CCMCacheCleanupBaseline.ps1` creates the CI, Baseline, and optional deployment via ConfigurationManager cmdlets
  - Configurable threshold (default 20 GB), weekly schedule

## [1.0.0] - 2026-03-10

### Added
- **ElevatedLauncher** — WinForms GUI for running applications under alternate credentials with saved target list and `Start-Process -Credential` execution
- **OSD-ComputerSetup** — WinPE hostname and OU selection GUI for MECM OSD task sequences, with batch launcher
- **Export-MECMCredential.ps1** — generates encrypted credential files for use during OSD
- **Remove-AppRegistryEntries.ps1** — cleans orphaned application registry entries from HKCR, HKLM, and HKCU with parameterized filtering
- **Set-MECMManagementPoint.ps1** — reconfigures MECM management point assignments
- **remove-appdeployments.ps1** — bulk removes application deployments from MECM
- **rename-extensions.ps1** — batch renames file extensions in a target directory

### Fixed
- HKCR filtering in Remove-AppRegistryEntries now applies all parameters against ProductName
- ElevatedLauncher verb corrected: `Refresh-ListView` renamed to `Update-ListView`
