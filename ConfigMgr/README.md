# ConfigMgr

Scripts for Microsoft Configuration Manager (ConfigMgr). Most scripts need the ConfigMgr console, which provides the `ConfigurationManager` PowerShell module.

## Subfolders

| Folder | Purpose |
|--------|---------|
| [`Applications/`](Applications/) | Creators for ConfigMgr applications, and the version upgrade tool. |
| [`Baselines/`](Baselines/) | Builders for Configuration Items and Configuration Baselines, grouped by category (Compliance, Configuration, CVE-Remediation, Hardening, Maintenance). |
| [`Client/`](Client/) | Scripts for clients: the self-service diagnostic and the management point reset. |
| [`CollectionAuditorGUI/`](CollectionAuditorGUI/) | Proof of concept: a WPF window that audits collections via read-only SQL and performs mass cleanup (including stripping RBAC admin scope assignments) via provider cmdlets. |
| [`CollectionCreatorGUI/`](CollectionCreatorGUI/) | Proof of concept: a WPF window that discovers installed software and creates device collections. |
| [`Collections/`](Collections/) | Creators for device collections. |
| [`DotNetCleanup/`](DotNetCleanup/) | Four steps and a runner that create collections, download, package, and uninstall Microsoft Windows Desktop Runtime versions. |
| [`Deployments/`](Deployments/) | Bulk scripts that deploy, distribute and remove applications. |
| [`Inventory/`](Inventory/) | Inventory of connected scanners with ConfigMgr Run Scripts and CMPivot. |
| [`OSD/`](OSD/) | WinPE prestart command for operating system deployment. |
| [`Reset/`](Reset/) | Zero-touch remote factory reset with automatic domain rejoin. |

## Files in this folder

| File | Purpose |
|------|---------|
| [`ConfigMgrSiteDrive.Tests.ps1`](ConfigMgrSiteDrive.Tests.ps1) | Pester tests for the site drive step of the ConfigMgr scripts. |
| [`ConfigMgrImport.Tests.ps1`](ConfigMgrImport.Tests.ps1) | Pester tests for the console module import of the ConfigMgr scripts. |
