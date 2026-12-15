# MsiRepairKit

Repairs a Windows Installer application whose cached source files or
registry data are missing or damaged. Two frequent causes are Windows
feature upgrades and antivirus software that removes installer files. A
broken install can block `msiexec /fv`, or let it succeed while a later
`/i` or `/x` fails.

## Contents

| File | Purpose |
|------|---------|
| `Invoke-MsiRepairKit.ps1` | One script with three modes: Capture, Repair and Restore. |

## How it works

### Capture (on a computer where the application works)

```powershell
.\Invoke-MsiRepairKit.ps1
```

1. Shows the per-machine Add or Remove Programs entries (64-bit and 32-bit).
   Select one or more entries.
2. Finds the Windows Installer products of the selection:
   - an MSI entry: the product;
   - a WiX Burn bundle, for example the Visual C++ runtimes: the bundle entry
     and each MSI package that the bundle registers in
     `Installer\Dependencies`;
   - a setup program entry, for example a suite with many component MSIs:
     the entry and the MSI products that you select in a second list
     (products from the same publisher are shown first).
3. Finds a full source package for each product, in this order:
   1. the Burn package cache (`%ProgramData%\Package Cache`, and the folder
      that the WiX Burn policy value `PackageCache` or `CacheLocation` in
      `HKLM\SOFTWARE\Policies\WiX\Burn` sets);
   2. vendor cache folders (`%ProgramData%\Citrix`, `%ProgramData%\VMware`)
      and the folders in `-AdditionalSourcePath`;
   3. the source list of the product.

   A package is a full source only when its ProductCode and package code
   match the installed product and all its cabinets exist. The cached copy
   in `%windir%\Installer` is never used, because Windows Installer removes
   the embedded cabinets from that copy. Applied patches (`.msp`) are found
   in the package cache, in the patch source list, or in the Windows
   Installer cache, which keeps the full patch.
4. Stops with a list of names when one product or patch has no usable
   source. No kit is written. Use `-AdditionalSourcePath` to give a folder
   with the full packages (for example a vendor layout or admin install).
5. Writes `<Name>_<Version>_repair` with:
   - `manifest.json`: products, patches, versions, sources, SHA-256 hashes;
   - `registry.json`: the Uninstall keys, `Classes\Installer` Products,
     Features, UpgradeCodes, Patches and Dependencies keys, the
     `UserData\S-1-5-18` Products and Patches keys, and the values of each
     component key that belong to the products;
   - `source\`, `patches\`, `bundle\`: the full packages, and next to each
     MSI package the transform files (`.mst`) that the product lists;
   - `installer\`: the cached transforms and icons of each product from
     `%windir%\Installer\{ProductCode}`;
   - `Repair-Install.ps1`, `Repair-Remove.ps1` and a copy of this script.

### Repair (on the broken computer)

Copy the kit folder to the computer and run one of the two scripts in an
elevated 64-bit PowerShell session:

| Script | Result |
|--------|--------|
| `Repair-Install.ps1` | Repairs the application and keeps it installed. |
| `Repair-Remove.ps1` | Repairs the application and then uninstalls it. |

Both scripts:

1. Check the kit files against their hashes.
2. Stop when an installed version, the patch level, or another product with
   the same upgrade code is not what the kit expects.
3. Save the current registry data of the kit keys to
   `registry-backup.json` in the run folder.
4. Write the known-good registry data. When the install folder on this
   computer is not the captured folder, the paths are changed to the local
   folder. A component value that already exists with another path is kept
   and logged. A source list value that already exists is kept. A
   `LocalPackage` value whose file exists is kept.
5. Put back missing package cache files, cached patches, cached transforms
   and icons, and the cached bundle program. Existing files are not
   changed.
6. Register the kit folders in the source list of each product and patch
   through the Windows Installer automation interface
   (`Installer.Product` and `Installer.Patch`, machine context): add the
   folder as network source 1, set the package name when it differs, and
   set the folder as the last used source. Windows Installer checks the
   last used source first. This step does not write the source list keys
   directly; only step 4 writes captured source list values, and only where
   this computer has none. When Windows Installer does not accept the
   source, the repair of that product does not run and the step reports
   `Failed`.
7. Run `msiexec /fvomus <ProductCode> /qn /norestart /l*v <log>` for each
   product.

`Repair-Remove.ps1` then runs the bundle `/uninstall` or the setup
program's quiet uninstall command, and `msiexec /x` with
`IGNOREDEPENDENCIES=ALL` for each product that is still installed. A
product whose WiX dependency provider lists a dependent that is not a bundle
of the kit is shared with another application. It is not uninstalled, and
the log names the dependents. The Uninstall entry of a bundle or setup
program is removed only when all its products are gone. An entry with no
product in the kit is removed only when its own uninstall step succeeded.

The run folder is `logs\<time>` in the kit folder, or
`%ProgramData%\MsiRepairKit\<kit>\<time>` when the kit folder is read-only.
It holds `repair.log`, one verbose msiexec log for each step, and the
registry backup.

Exit codes: `0` success, `3010` success with a restart required, `1`
failure.

Add `-WhatIf` to see the steps without a change. With `-WhatIf` no run
folder, `repair.log` or registry backup is made; the messages go to the
console only.

### Restore

```powershell
.\Invoke-MsiRepairKit.ps1 -RestoreBackupPath '<run folder>\registry-backup.json'
```

Writes a registry backup back. Keys and values that did not exist at the
time of the backup are not removed.

## Parameters

| Parameter | Mode | Purpose |
|-----------|------|---------|
| `-ArpKeyName` | Capture | Uninstall key names (product codes or bundle ids) to capture with no selection window. For a setup program entry, also give the product codes of its MSI products. |
| `-OutputPath` | Capture | Folder that gets the kit folder. Default: the script folder. |
| `-AdditionalSourcePath` | Capture | More folders to search for full MSI and MSP packages. |
| `-IncludeSystemComponent` | Capture | Also show hidden entries (`SystemComponent = 1`). |
| `-NoGridView` | Capture | Numbered console list in place of `Out-GridView`. |
| `-Repair` | Repair | Selects repair mode. |
| `-KitPath` | Repair | The kit folder. Default: the script folder. |
| `-Action` | Repair | `Install` or `Remove`. |
| `-AllowMissingRegistration` | Repair | Continue when no registry data of the products exists. |
| `-RestoreBackupPath` | Restore | The `registry-backup.json` file to write back. |

## Limits

- Per-machine installations only. Per-user installations are not captured.
- The kit is for one version and patch level. Make a new kit after an
  upgrade or a new patch.
- Use a kit only on Windows with the same bitness as the capture computer.
- A package with uncompressed files needs its whole source folder, and the
  script copies all of that folder.
- On Windows 11 version 24H2 on Arm64, Windows Installer replaces known
  redistributables (for example Visual C++ runtimes and MFC) in
  `C:\Windows` only when the installed file is older, even with
  `/fvomus`. A damaged file of the same version is not replaced there.
- The `SearchOrder` policy of Windows Installer can change the order of
  source types. The kit folders are network sources.
- The kit writes registry data from its capture. Windows Installer has no
  interface to write product registration, so this part is a direct
  registry write. The keys are internal to Windows Installer and their
  layout can change in a later Windows version.
- Repair mode puts back cached files only when they are missing.
  Microsoft states that cached Windows Installer files are unique to each
  computer. A kit made on another computer can still repair the product,
  because `/fv` caches the package again from the kit source.

## Requirements

Windows PowerShell 5.1 or PowerShell 7, 64-bit, in an elevated session.

## Microsoft documentation

- [Command-Line Options (msiexec)](https://learn.microsoft.com/windows/win32/msi/command-line-options)
- [Product.SourceListAddSource method](https://learn.microsoft.com/windows/win32/msi/product-sourcelistaddsource)
- [MsiSourceListAddSourceExW function](https://learn.microsoft.com/windows/win32/api/msi/nf-msi-msisourcelistaddsourceexw)
- [Installer.ProductInfo property](https://learn.microsoft.com/windows/win32/msi/installer-productinfo)
- [REINSTALLMODE property](https://learn.microsoft.com/windows/win32/msi/reinstallmode)
- [Source Resiliency](https://learn.microsoft.com/windows/win32/msi/source-resiliency)
- [Product object](https://learn.microsoft.com/windows/win32/msi/product-object)
- [Patch object](https://learn.microsoft.com/windows/win32/msi/patch-object)
- [Product.SourceListInfo property](https://learn.microsoft.com/windows/win32/msi/product-sourcelistinfo)
- [MsiSourceListSetInfoW function](https://learn.microsoft.com/windows/win32/api/msi/nf-msi-msisourcelistsetinfow)
- [Package Codes](https://learn.microsoft.com/windows/win32/msi/package-codes)
- [TRANSFORMS property](https://learn.microsoft.com/windows/win32/msi/transforms)
- [Secured Transforms](https://learn.microsoft.com/windows/win32/msi/secured-transforms)
- [Installation Context](https://learn.microsoft.com/windows/win32/msi/installation-context)
- [Windows Installer Best Practices](https://learn.microsoft.com/windows/win32/msi/windows-installer-best-practices)
- [Missing Windows Installer cache requires a computer rebuild](https://learn.microsoft.com/troubleshoot/windows-client/application-management/missing-windows-installer-cache)

## WiX documentation

- [Redirect the package cache using registry-based policy](https://devblogs.microsoft.com/setup/redirect-the-package-cache-using-registry-based-policy/)
- [Allow administrators and users to redefine the payload cache locations](https://wixtoolset.org/docs/development/wips/allow-administrators-and-users-to-redefine-the-payload-cache-locations)
- [Packaging caching in Burn](https://devblogs.microsoft.com/setup/packaging-caching-in-burn/)
