# General Scripts

A collection of PowerShell utility scripts organized by category.

## Repository layout

Each folder has a `README.md` that lists its subfolders and files and says what each one is for.

| Entry | Purpose |
|---|---|
| [AppUpdates/](AppUpdates/) | Scripts that update an installed application silently when the installer is newer. |
| [CodeQuality/](CodeQuality/) | Tools that check and repair PowerShell and WPF source code. |
| [DotNet/](DotNet/) | Tools for .NET assemblies. |
| [Drivers/](Drivers/) | Tools for the Windows driver store. |
| [ElevatedLauncher/](ElevatedLauncher/) | GUI for starting applications under alternate credentials. |
| [Filesystem/](Filesystem/) | Tools for files and file names. |
| [HyperV/](HyperV/) | Tools that look inside a Hyper-V virtual machine from the host. |
| [MECM/](MECM/) | Configuration Manager (ConfigMgr) scripts: applications, baselines, collections, OSD, client tools. |
| [Office/](Office/) | Tools for Microsoft Office files. |
| [Teams/](Teams/) | Tools for Microsoft Teams. |
| [Registry/](Registry/) | Tools that search, clean or build registry data. |
| [SSMS/](SSMS/) | Tools that keep SQL Server Management Studio 21 and 22 up to date. |
| [Uninstall/](Uninstall/) | Tools that remove installed applications. |
| [native-installers/](native-installers/) | Read-only metadata readers for Windows installer formats. |
| [WindowsRepair/](WindowsRepair/) | Small check and repair scripts for Windows clients and servers. Each runs on this computer (ConfigMgr script, package, task sequence) or on remote computers with `-ComputerName`. [ClientHealth/](WindowsRepair/ClientHealth/) runs them on many computers with a grid and a repair step (proof of concept). |
| [WindowsInstaller/](WindowsInstaller/) | Tools that repair Windows Installer (MSI) applications. |
| [CHANGELOG.md](CHANGELOG.md) | History of the changes, newest first. |
| [LICENSE](LICENSE) | MIT license. |
| [.coderabbit.yaml](.coderabbit.yaml) | Settings for the CodeRabbit pull request review. |
| [.github/](.github/) | `FUNDING.yml` (the GitHub Sponsors button). It has no `README.md` on purpose: GitHub would show that file in place of this one. |

## AppUpdates

| Script | Description |
|---|---|
| [Update-AdobeCreativeCloud/](AppUpdates/Update-AdobeCreativeCloud/) | Silently updates the Adobe Creative Cloud desktop app when the installer (standalone `Set-up.exe`, Admin Console package `setup.exe` or `.msi`) is newer than the installed copy. Waits for other installs, stops the desktop app processes, runs `--silent`, verifies the version afterward. Exit codes 0, 3010, 1 to 6. |

## Filesystem

| Script | Description |
|---|---|
| [rename-extensions.ps1](Filesystem/rename-extensions.ps1) | Rename file extensions for safe transfer (`.ps1` -> `.notps1`), restore with `-Undo`, zip with `-Archive` |
| [ConvertTo-Icon.ps1](Filesystem/ConvertTo-Icon.ps1) | Convert PNG/JPG/BMP to multi-size .ico file (256/48/32/16px). CLI mode (`-FileIn`/`-FileOut`) and drag-and-drop GUI mode. |

## ElevatedLauncher

| Script | Description |
|---|---|
| [ElevatedLauncher.ps1](ElevatedLauncher/ElevatedLauncher.ps1) | WinForms GUI for launching applications under alternate (elevated) credentials. Stores AES-encrypted credentials on disk and persists a user-defined app list in JSON. |

## MECM

| Script | Description |
|---|---|
| [Applications/SpecExec/](MECM/Applications/SpecExec/) | Creates six standalone speculative-execution remediation applications: one DT each, registry detection, mandatory reboot, no custom requirements. |
| [WinPE/OSD-ComputerSetup/](MECM/WinPE/OSD-ComputerSetup/) | WinPE prestart command (no ServiceUI) for OSD that collects a computer role (OU) and hostname, validates the hostname (8 alphanumeric chars), checks ConfigMgr for duplicates via WMI, and sets task sequence variables. `OSD-ComputerSetup.bat` is the wrapper for the boot media and returns exit code 1630 on failure to halt the task sequence. |
| [AppVersionUpgrade/](MECM/AppVersionUpgrade/) | Find deployed applications that are newer than the installed copies, create `<App> - LT <version>` collections for the devices below, and deploy to them. Four scripts: a read-only report, a collection creator, a deployment creator, and a WPF window (`Start-AppVersionUpgrade.ps1`) over the three. |
| [Export-MECMCredential.ps1](MECM/Export-MECMCredential.ps1) | Generates AES-encrypted credential files (mecm.key, mecm.user, mecm.pass) for use by OSD-ComputerSetup.ps1 during WinPE imaging. |
| [Set-MECMManagementPoint.ps1](MECM/Set-MECMManagementPoint.ps1) | Force MECM clients to use a specific Management Point by cleaning cached MP references in registry, WMI, and CCM data stores. Supports batch deployment via PS-Remote. |
| [remove-appdeployments.ps1](MECM/remove-appdeployments.ps1) | Remove all deployments for a specific MECM application with review and confirmation. |
| [deploy-allapps.ps1](MECM/deploy-allapps.ps1) | Create a Required Install deployment for every CM application against a target collection. Lab / first-pass testing helper. |
| [deploy-undeployedapps.ps1](MECM/deploy-undeployedapps.ps1) | Create a Required Install deployment only for applications that currently have no deployment anywhere. Idempotent gap-filler. |
| [distribute-allcontent.ps1](MECM/distribute-allcontent.ps1) | Distribute content for every CM application to a DP group. Optional `-NamePattern` filter; treats "already targeted" as a non-error. |
| [remove-allapps.ps1](MECM/remove-allapps.ps1) | Bulk-remove every CM application in the site. Refuses if any application still has a deployment. |
| [remove-alldeployments.ps1](MECM/remove-alldeployments.ps1) | Remove every application deployment in the site (all apps, all collections). Destructive; intended for lab resets. |
| [remove-deploymentsbypattern.ps1](MECM/remove-deploymentsbypattern.ps1) | Remove every deployment of pattern-matched apps on a target collection without recreating any new deployment. |
| [set-availabledeployment.ps1](MECM/set-availabledeployment.ps1) | Switch pattern-matched apps from any existing deployment to a Required-less Available deployment on a collection. |
| [switch-deploymentstouninstall.ps1](MECM/switch-deploymentstouninstall.ps1) | For every application in the site, remove any existing deployment on a collection and create a Required Uninstall deployment there, with a `-KeepInstalledPattern` exclusion regex. |
| [cachebaseline/](MECM/cachebaseline/) | MECM Configuration Baseline for automated CCM cache cleanup. Clears non-persistent cache content on a weekly schedule while preserving pinned content. Includes CI/CB creation script, standalone discovery/remediation scripts, and deployment docs. |
| [client-check/](MECM/client-check/) | End-user self-service diagnostic tool for "I can't install this from Software Center" triage. Generates a self-contained HTML report of device state (OS, uptime, system drive free, network + MAC, computer DN + Entra join, Registry.pol signature, pending reboot, installed apps 32/64/user, MECM client status) plus the last 20 errors and warnings in a 24h window across 25+ CCM logs and the SCClient user log. Shared-read so it coexists with CcmExec; reads `.log` and `.lo_`. Banner up top tells the user to reboot before submitting a ticket when applicable. Opens in Edge. |
| [WinPE/OSD-ComputerSetup/Gather-ADOUandHostname.ps1](MECM/WinPE/OSD-ComputerSetup/Gather-ADOUandHostname.ps1) | Pre-WinPE OSD refresh step. Captures the current hostname and AD OU into the `OSDComputerName` / `OSDDomainOUName` task-sequence variables so a rebuilt machine retains its identity and OU placement. Gate the step with `_SMSTSLaunchMode equals "SMS"`. |
| [CI-CB/](MECM/CI-CB/) | MECM Configuration Item / Baseline builders using native `Add-CMComplianceSettingRegistryKeyValue` (inline value-rule attachment), grouped under Compliance / Hardening / CVE-Remediation folders. Each control folder carries a `metadata.psd1` describing its reg surface, OS scope, and the CI/CB it produces. |
| [CI-CB/.../New-IntelSpecExecBaseline.ps1](MECM/CI-CB/CVE-Remediation/Intel-SpecExec-Mitigations/New-IntelSpecExecBaseline.ps1) | Bundled Intel speculative-execution mitigation CI/CB in HT-enabled and HT-disabled variants, covering 12 CVEs (Spectre v2, Meltdown, SSBD, L1TF, MDS family, TAA, SRBDS, BHI) via the `FeatureSettingsOverride` / `FeatureSettingsOverrideMask` DWORDs. Bit values per KB4072698 / KB4073119. |
| [CI-CB/.../New-SMBv1DisableBaseline.ps1](MECM/CI-CB/Compliance/SMBv1-Disable/New-SMBv1DisableBaseline.ps1) | Disables the SMBv1 server protocol (`LanmanServer\Parameters\SMB1 = 0`). Server-side scope; the client redirector is feature-removed on Win10 1709+ / Server 2019+. |
| [CI-CB/.../New-TLSLegacyDisableBaseline.ps1](MECM/CI-CB/Compliance/TLS-Legacy-Disable/New-TLSLegacyDisableBaseline.ps1) | Disables SSL 2.0/3.0 + TLS 1.0/1.1 in SCHANNEL (server + client), enables TLS 1.2, and forces .NET 4.x strong crypto in both bitness paths. 24 native DWORD settings on one CI. |
| [CI-CB/.../New-LLMNRDisableBaseline.ps1](MECM/CI-CB/Hardening/LLMNR-Disable/New-LLMNRDisableBaseline.ps1) | Disables LLMNR (`DNSClient\EnableMulticast = 0`) to block Responder-style name-resolution poisoning. |
| [CI-CB/.../New-DODownloadModeBaseline.ps1](MECM/CI-CB/Configuration/DeliveryOptimization-DownloadMode/New-DODownloadModeBaseline.ps1) | Enforces Delivery Optimization `DODownloadMode` per OS class -- clients = 0, servers = 99. One CI + baseline each, deployed to separate collections. |
| [CI-CB/.../New-WDigestDisableBaseline.ps1](MECM/CI-CB/Hardening/WDigest-Disable/New-WDigestDisableBaseline.ps1) | Disables WDigest plaintext credential caching (`UseLogonCredential = 0`). Blocks Mimikatz cleartext recovery from LSASS. |
| [CI-CB/.../New-LSAProtectionBaseline.ps1](MECM/CI-CB/Hardening/LSA-Protection/New-LSAProtectionBaseline.ps1) | Enables LSA Protection (`RunAsPPL = 1`) so LSASS runs as a Protected Process Light. Reboot required to engage. |
| [CI-CB/.../New-NTLMHardeningBaseline.ps1](MECM/CI-CB/Hardening/NTLM-Hardening/New-NTLMHardeningBaseline.ps1) | Enforces NTLMv2-only authentication (`LmCompatibilityLevel = 5`; refuse LM & NTLMv1). |
| [CI-CB/.../New-SMBSigningBaseline.ps1](MECM/CI-CB/Hardening/SMB-Signing-Require/New-SMBSigningBaseline.ps1) | Requires SMB signing on client + server (`RequireSecuritySignature = 1`). Defeats SMB relay / MITM lateral movement. |
| [CI-CB/.../New-AnonymousEnumerationBaseline.ps1](MECM/CI-CB/Hardening/Anonymous-Enumeration-Restrict/New-AnonymousEnumerationBaseline.ps1) | Restricts anonymous / null-session enumeration (`RestrictAnonymous`, `RestrictAnonymousSAM`, `EveryoneIncludesAnonymous`). |
| [CI-CB/.../New-UACRemoteRestrictionBaseline.ps1](MECM/CI-CB/Compliance/UAC-Remote-Restriction/New-UACRemoteRestrictionBaseline.ps1) | Keeps UAC remote token filtering on (`LocalAccountTokenFilterPolicy = 0`). Blocks local-admin PtH lateral movement. |
| [CI-CB/.../New-NoElevatedInstallBaseline.ps1](MECM/CI-CB/Compliance/Installer-Elevated-Disable/New-NoElevatedInstallBaseline.ps1) | Disables Windows Installer `AlwaysInstallElevated` (HKLM = 0). Removes a local privilege-escalation primitive. |
| [CI-CB/.../New-ScriptBlockLoggingBaseline.ps1](MECM/CI-CB/Compliance/PowerShell-ScriptBlock-Logging/New-ScriptBlockLoggingBaseline.ps1) | Enables PowerShell script block logging (`EnableScriptBlockLogging = 1`, event 4104). Detective only. |
| [CI-CB/.../New-AutorunDisableBaseline.ps1](MECM/CI-CB/Compliance/Autorun-Disable/New-AutorunDisableBaseline.ps1) | Disables Autorun/Autoplay on all drive types (`NoDriveTypeAutoRun = 255`). |
| [CI-CB/.../New-RDPHardeningBaseline.ps1](MECM/CI-CB/Compliance/RDP-NLA-Encryption/New-RDPHardeningBaseline.ps1) | Requires RDP Network Level Authentication + TLS (`UserAuthentication = 1`, `SecurityLayer = 2`). |
| [CI-CB/.../New-AcrobatAllToolsPaneFixBaseline.ps1](MECM/CI-CB/Configuration/Acrobat-AllToolsPane-Fix/New-AcrobatAllToolsPaneFixBaseline.ps1) | Temporary Adobe workaround for the Acrobat All Tools pane disappearing on Edit PDF (`FeatureLockDown\bGenCoverPagesLabelStrings = 1`). Retire after Adobe's patch. |
| [CI-CB/Maintenance/User-Profile-Cleanup/](MECM/CI-CB/Maintenance/User-Profile-Cleanup/) | Profile cleanup in three forms that share one engine: a CI + baseline, a package + program on a recurring schedule, or a task sequence Run Command Line step. Each creator asks for a day count (30, 60, 90, ...) and puts it in the object names, e.g. `Maintenance: User Profile Cleanup - 90 Days`. Removes profiles unused for N days (folder, `NTUSER.DAT` hive, `ProfileList` key) plus orphaned `ProfileList` keys, `ProfileGuid` keys and profile folders. Never touches loaded profiles, the built-in Administrator or system profiles. Account include/exclude patterns, detect-only mode, stage-only / script-only export. `Invoke-UserProfileCleanupRemote.ps1` runs it on remote computers through WinRM. |
| [Collections/New-HTBasedCollections.ps1](MECM/Collections/New-HTBasedCollections.ps1) | Creates HT-Enabled / HT-Disabled query collections (WQL against `SMS_G_System_PROCESSOR`) used to target the bundled spec-exec baselines by Hyper-Threading state. |
| [Collections/New-OSClassCollections.ps1](MECM/Collections/New-OSClassCollections.ps1) | Creates "Devices: Windows Clients" (ProductType 1) + "Devices: Windows Servers" (ProductType 2/3) query collections; deploy targets for per-OS-class baselines. |
| [Collections/New-SpecExecTargetCollections.ps1](MECM/Collections/New-SpecExecTargetCollections.ps1) | Creates the 12 "SpecExec: ..." query collections -- {Workstations, Servers, Hyper-V Hosts} x {Intel, AMD} x {HT Enabled, HT Disabled} -- that map 1:1 to the `Registry/New-SpecExecBitmask.ps1` permutations. Preflights `SMS_G_System_SERVER_FEATURE` before creating anything. |
| [Collections/New-WindowsDevicesCollection.ps1](MECM/Collections/New-WindowsDevicesCollection.ps1) | Creates "All Windows Devices" query collection; universal deploy target for fleet-wide CI/CB baselines. |
| [Collections/New-ScannerCollections.ps1](MECM/Collections/New-ScannerCollections.ps1) | Guided scanner collection builder. Discovers scanner models in hardware inventory (WQL against `SMS_G_System_PNP_DEVICE_DRIVER`), shows each with its device count, and prompts yes / no / edit / all / quit per model, then creates a "Scanners: All" parent plus one query collection per chosen model. Existing collections are skipped. `-Discover` lists only, `-All` runs unattended, `-UseClassGuid` switches to the Imaging class GUID once that property is inventoried. |
| [Scanner-Inventory/](MECM/Scanner-Inventory/) | Catalogs connected scanners (Fujitsu fi-series / ScanSnap, Canon, Lexmark, Ricoh; other brands tagged `Other`). `Get-ConnectedScanners.ps1` for ConfigMgr Run Scripts returns compact JSON per device from `Win32_PnPEntity` (Imaging class plus driverless devices of the four brands), stays under the 4 KB output limit, and exits 1 with `ERROR:` text on failure. README carries matching CMPivot queries. |

## HyperV

| Script | Description |
|---|---|
| [Watch-VMLog.ps1](HyperV/Watch-VMLog.ps1) | Tail a log file inside a Hyper-V VM via PowerShell Direct. Polls every N seconds, color-codes ERROR (red) and WARNING (yellow) lines. |
| [Get-VMLogInventory.ps1](HyperV/Get-VMLogInventory.ps1) | Discover running processes and log files across common paths (C:\, Windows\Temp, SMS logs, user temp) inside a Hyper-V VM. |

## Drivers

| Script | Description |
|---|---|
| [Remove-DriverStoreEntries.ps1](Drivers/Remove-DriverStoreEntries.ps1) | Remove stubborn drivers from the Windows driver store by regex pattern. Force-removes via pnputil and deletes FileRepository folders with takeown/icacls. Default pattern targets Alienware Command Center (AWCC) reinstall loop. Supports -WhatIf. |

## Registry

| Script | Description |
|---|---|
| [Remove-AppRegistryEntries.ps1](Registry/Remove-AppRegistryEntries.ps1) | Remove orphaned or corrupt application registry entries from Uninstall and Installer hives when the original MSI source is missing. Supports wildcard matching on DisplayName, DisplayVersion, and Publisher with AND logic. |
| [Search-ARPEntries.ps1](Registry/Search-ARPEntries.ps1) | Read-only ARP search across HKLM Uninstall (x64 + x86) and HKCR Installer\Products. AND-matched wildcards on DisplayName, DisplayVersion, and Publisher. |
| [New-SpecExecBitmask.ps1](Registry/New-SpecExecBitmask.ps1) | WPF helper that builds the `FeatureSettingsOverride` / `FeatureSettingsOverrideMask` bitmask from checkbox-selected mitigations (Intel bundle, BHI, AMD BTC, AMD Inception) and HT state, then writes a small remediation `.ps1`. Bit values per KB4072698 / KB4073119. Deploy targets: `MECM/Collections/New-SpecExecTargetCollections.ps1`. |

## WindowsInstaller

| Script | Description |
|---|---|
| [MsiRepairKit/](WindowsInstaller/MsiRepairKit/) | Captures a known-good MSI application (all Windows Installer registry data and the full source packages, including Burn bundles and multi-MSI suites) into a `<Name>_<Version>_repair` folder with `Repair-Install.ps1` and `Repair-Remove.ps1`. The repair scripts check the version and patch level, back up and restore the registry data, set the kit as the source, and run `msiexec /fvomus` (then `/x` for remove). |
## SSMS

| Script | Description |
|---|---|
| [Update-SSMS.ps1](SSMS/Update-SSMS.ps1) | Silently updates installed SSMS 21 and 22 when the installer on hand is newer. Sets the `RemoveOos` policy value and the per-instance "remove out-of-support" and "add recommended components" update settings first. Does nothing when SSMS is current. |
## Uninstall

| Script | Description |
|---|---|
| [Uninstall-Application.ps1](Uninstall/Uninstall-Application.ps1) | Finds an application in Add or Remove Programs by `-Name`, `-Version` (or a version range) and `-Publisher`, and uninstalls it silently. MSI: `msiexec /x {ProductCode} /qn` with a log. EXE: the QuietUninstallString, or the UninstallString with the silent switches of Inno Setup, NSIS, WiX Burn, InstallShield or Squirrel. `-Arguments` adds to or replaces the arguments. Waits for all child processes, checks that the entry is gone, and returns a clear exit code. `-ListOnly` and `-WhatIf` run nothing. |

## CodeQuality

| Script | Description |
|---|---|
| [Find-EmptyCatchBlocks.ps1](CodeQuality/Find-EmptyCatchBlocks.ps1) | AST-based finder for empty `catch {}` blocks across `.ps1` / `.psm1` files. Audit error-handling coverage in a module or script tree. |
| [Test-ScriptSyntax.ps1](CodeQuality/Test-ScriptSyntax.ps1) | AST parse-error checker across a path; returns exit code 1 when any script fails to parse. Drop-in pre-commit / CI gate. |
| [Fix-PsClosures.py](CodeQuality/Fix-PsClosures.py) | Rewrites bare scriptblock closures to append `.GetNewClosure()` where a captured variable would otherwise go stale. Idempotent; offset-safe. |
| [Fix-WpfButtonCasing.py](CodeQuality/Fix-WpfButtonCasing.py) | Inserts `Controls:ControlsHelper.ContentCharacterCasing="Normal"` on WPF `<Button>` elements. Idempotent. |

## DotNet

| Script | Description |
|---|---|
| [Get-AssemblyInfo.ps1](DotNet/Get-AssemblyInfo.ps1) | Reflection-based .NET DLL inspector. Enumerates public types with their declared properties, methods (excluding property accessors), and custom attributes. |

## Native Installers

Single-purpose read-only metadata extractors for Windows installer
packages. Native-only: PowerShell + .NET BCL + documented Windows COM,
no bundled DLLs, no third-party modules, no external tools. See
[native-installers/README.md](native-installers/README.md) for the
full guarantee and per-script details.

| Script | Description |
|---|---|
| [Get-NuspecMetadata.ps1](native-installers/Get-NuspecMetadata.ps1) | Read `.nuspec` identity fields from a `.nupkg` (NuGet / Chocolatey). |
| [Get-IntunewinMetadata.ps1](native-installers/Get-IntunewinMetadata.ps1) | Read unencrypted `Detection.xml` from a `.intunewin` package; AES key fields redacted by default. |
| [Get-MsixMetadata.ps1](native-installers/Get-MsixMetadata.ps1) | Read `AppxManifest.xml` from a single `.msix` / `.appx`. |
| [Get-MsixBundleMetadata.ps1](native-installers/Get-MsixBundleMetadata.ps1) | Read `AppxBundleManifest.xml` + inner-package list from a `.msixbundle` / `.appxbundle`. |
| [Get-PsadtMetadata.ps1](native-installers/Get-PsadtMetadata.ps1) | Detect PSAppDeployToolkit v3 / v4 inside a zip and extract `AppVendor` / `AppName` / `AppVersion` / `AppArch` / `AppLang` / `AppRevision`. |
| [Get-SquirrelMetadata.ps1](native-installers/Get-SquirrelMetadata.ps1) | Scan first 32 KiB of an EXE for Squirrel.Windows / Electron-Squirrel installer markers. |
| [Get-MsiPropertiesNative.ps1](native-installers/Get-MsiPropertiesNative.ps1) | Read every row of an MSI Property table via `WindowsInstaller.Installer` COM. |
| [Get-MsiSummaryInfoNative.ps1](native-installers/Get-MsiSummaryInfoNative.ps1) | Read the MSI Summary Information stream via `WindowsInstaller.Installer` COM. |
| [Get-MspMetadataNative.ps1](native-installers/Get-MspMetadataNative.ps1) | Read MSP Summary Information + `MsiPatchMetadata` table via `WindowsInstaller.Installer` COM. |
| [Get-WixBurnMetadata.ps1](native-installers/Get-WixBurnMetadata.ps1) | Read the WiX Burn `.wixburn` PE section's `BURN_SECTION` header to extract the BundleId GUID. |

## Office

| Script | Description |
|---|---|
| [Sign-ExcelMacros/](Office/Sign-ExcelMacros/) | WPF drag-and-drop tool that signs the VBA projects in Excel macro files (.xlsm, .xlsb, .xltm, .xlam, .xls, .xlt, .xla) with a code-signing certificate from the user's store. Recursive folder scan skips files without macros. Prompts to import a .pfx when no signing certificate exists, or to choose when several do. Requires the Microsoft Office SIP. |

## Teams

| Script | Description |
|---|---|
| [New-TeamsChatRoom/](Teams/New-TeamsChatRoom/) | WinForms GUI that creates an empty private Team room or a named group chat with members from JSON. **Add from list...** resolves SAM/email lines via RSAT AD into persisted `users.json`. Auto-installs Graph + MicrosoftTeams; Graph first with Teams-module fallback. |

## WindowsRepair

| Script | Description |
|---|---|
| [Get-PendingRebootStatus.ps1](WindowsRepair/Get-PendingRebootStatus.ps1) | Reports whether a restart is pending, and why (CBS, Windows Update, file renames, rename, domain join, ConfigMgr client). Read-only. |
| [Repair-RegistryPol.ps1](WindowsRepair/Repair-RegistryPol.ps1) | Reads the whole `Registry.pol` file. Backs up and rebuilds a corrupt file with `gpupdate /force`, then starts the ConfigMgr policy and scan cycles. |
| [Reset-WindowsUpdateComponents.ps1](WindowsRepair/Reset-WindowsUpdateComponents.ps1) | Resets BITS, wuauserv, cryptsvc, `qmgr*.dat`, `SoftwareDistribution` and `catroot2`. Optional default service security. |
| [Repair-WmiRepository.ps1](WindowsRepair/Repair-WmiRepository.ps1) | Verifies, backs up and salvages the WMI repository. Optional DLL registration and MOF compile, last-step reset and ConfigMgr client repair. |
| [Repair-ComponentStore.ps1](WindowsRepair/Repair-ComponentStore.ps1) | DISM `/RestoreHealth` from Windows Update or a WIM, ESD, ISO or folder source, then `sfc /scannow` with the result from `CBS.log`. |
| [Repair-DomainSecureChannel.ps1](WindowsRepair/Repair-DomainSecureChannel.ps1) | Checks the domain secure channel. `-Repair` resets it (`nltest /sc_reset`, then `Test-ComputerSecureChannel -Repair`). |
| [Find-OrphanedInstallerFiles.ps1](WindowsRepair/Find-OrphanedInstallerFiles.ps1) | Finds unused `.msi` and `.msp` files in `%windir%\Installer` and missing packages. `-MoveTo` moves orphans out with a manifest; never deletes. |
| [Find-UnquotedExecutablePath.ps1](WindowsRepair/Find-UnquotedExecutablePath.ps1) | Finds unquoted program paths with spaces (CWE-428) and missing programs in services, tasks, Uninstall strings, class commands, Run keys and Active Setup. `-Fix` quotes them with a backup. |
| [Repair-TimeSync.ps1](WindowsRepair/Repair-TimeSync.ps1) | Measures the time difference and sets the W32Time source for the role of the computer, then resyncs. |

## Prerequisites

| Requirement | Details |
|---|---|
| **PowerShell** | 5.1+ |
| **MECM scripts** | ConfigurationManager module (MECM console installed) where noted |
| **Office/Sign-ExcelMacros** | Microsoft Office Subject Interface Packages (SIP) registered for the PowerShell bitness |
| **Teams/New-TeamsChatRoom** | Auto-installs Microsoft.Graph.* + MicrosoftTeams (or preinstall + `-SkipModuleInstall`); delegated `User.Read` / `Chat.Create` / `Team.Create`; optional RSAT ActiveDirectory |

## License

MIT
