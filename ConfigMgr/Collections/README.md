# Collections

Standalone PowerShell scripts that create reusable MECM device collections backed by hardware-inventory WQL queries. Each script is self-contained: connect → create collection(s) → attach query rule → trigger evaluation.

These collections serve two purposes:

1. **Targeting for baseline deployments** that require host-attribute segmentation (e.g., Intel HT state for the bundled speculative-execution mitigations).
2. **Audit visibility** -- the membership of a collection is itself a finding. HT-disabled workstations, BitLocker-off laptops, 32-bit OS in a 64-bit fleet, etc.

Run the scripts directly from a workstation with the MECM admin console installed.

## Catalog

| Script | Creates | Used by |
|--|--|--|
| [`New-HTBasedCollections.ps1`](New-HTBasedCollections.ps1) | "Devices: Hyperthreading Enabled" + "Devices: Hyperthreading Disabled" | `Baselines/CVE-Remediation/Intel-SpecExec-Mitigations/` |
| [`New-SpecExecTargetCollections.ps1`](New-SpecExecTargetCollections.ps1) | 12 "SpecExec: ..." collections -- {Workstations, Servers, Hyper-V Hosts} x {Intel, AMD} x {HT Enabled, HT Disabled}. Checks `SMS_G_System_SERVER_FEATURE` before it creates anything. | Deployment targets for `Windows/Registry/New-SpecExecBitmask.ps1` output |
| [`New-OSClassCollections.ps1`](New-OSClassCollections.ps1) | "Devices: Windows Clients" (ProductType 1) + "Devices: Windows Servers" (ProductType 2/3) | `Baselines/Configuration/DeliveryOptimization-DownloadMode/` |
| [`New-WindowsDevicesCollection.ps1`](New-WindowsDevicesCollection.ps1) | "All Windows Devices" | Fleet-wide `Baselines/Hardening/` + `Baselines/Compliance/` baselines |
| [`New-ScannerCollections.ps1`](New-ScannerCollections.ps1) | "Scanners: All" parent + one collection per scanner model. Guided: discovers models in hardware inventory, shows each with its device count, and asks yes / no / edit per model before creating anything. `-Discover` lists only; `-All` runs unattended; `-UseClassGuid` uses the Imaging class GUID. | Scanner catalog; pairs with `../Inventory/` |

## Convention

| | Pattern |
|--|--|
| Filename | `New-<DomainShortName>Collections.ps1` (plural when the script creates multiple related collections) |
| Sibling README | optional per-script, mandatory if WQL is non-obvious or there's lifecycle/operational guidance |
| Required params | `-SiteCode`, `-SiteServer` |
| Optional params | `-LimitingCollectionName` (default sensible per script), collection name overrides |
| Refresh type | `Both` (incremental + daily full) for hardware-inventory-driven collections; `Periodic` for static or rarely-changing definitions |
| Refresh type exception | `New-ScannerCollections.ps1` uses `Periodic` only: it can create dozens of collections, hardware-inventory queries only change membership on a scheduled update, and Microsoft recommends staying under about 200 incremental collections |
| Triggers `Invoke-CMCollectionUpdate` at end | Yes -- so the engineer doesn't sit waiting for the next scheduled refresh |
