# Client Health (proof of concept)

One tool that runs the Windows repair checks on many computers, shows the result as a grid, and repairs what it finds. It has a command line and a window. The checks are files in the [Checks](Checks/) folder: add a file to add a check (and a column), remove it to drop the check.

| File | Purpose |
|---|---|
| [Invoke-ClientHealth.ps1](Invoke-ClientHealth.ps1) | Command line: scan, report, then repair with `-Grid` (Out-GridView) or `-Repair`. |
| [Start-ClientHealthGui.ps1](Start-ClientHealthGui.ps1) | Window (WPF): targets, credential, checks, scan, one row for each computer, repair, export. |
| [ClientHealthWindow.xaml](ClientHealthWindow.xaml) | Layout of the window. |
| [ClientHealth.psm1](ClientHealth.psm1) | Shared code: targets, AD search, check loader, scan, repair, matrix, reports. |
| [Checks/](Checks/) | The checks. One file for each check. |
| [ClientHealth.Tests.ps1](ClientHealth.Tests.ps1) | Pester 5 tests with fake checks (no WinRM, no AD, no change). |

Windows PowerShell 5.1 or PowerShell 7 on Windows. No module or DLL outside Windows is necessary. The AD search uses the ActiveDirectory module when it is installed, else ADSI.

## How it works

1. **Targets.** The names are added together from all sources that you give, and duplicates are removed (a short name and its FQDN count as one when exactly one FQDN has that short name; the FQDN is kept).
   - Names: short name, FQDN or IP address.
   - List file: a text file (one or more names in each line, `#` starts a comment) or a CSV file with a `DNSHostName`, `FQDN`, `ComputerName`, `Name`, `Computer` or `HostName` column.
   - AD group: name, sAMAccountName or distinguished name. Nested groups are included (`LDAP_MATCHING_RULE_IN_CHAIN`), and so are the computers whose primary group it is, so `Domain Computers` works.
   - OU: distinguished name. The OU and its child OUs (`-SearchScope OneLevel` for the OU only).
   - Disabled computer accounts are left out unless you include them.
   - No target: the checks run on this computer. This is the form for ConfigMgr under SYSTEM. A target parameter or pipeline that is given but yields no computer stops the run with exit code 3.
2. **Connection test.** One WinRM call goes to all targets at the same time. A computer that does not answer gets one `Unreachable` row and nothing else runs on it. A computer where the account is not an administrator gets an `Issue` row in the `Connection` column.
3. **Scan.** Each check runs in check mode on the computers that answered. No check changes a computer in this mode. A script check fans out by itself (`-ComputerName`, `-Credential`, `-ThrottleLimit`); a script-block check runs through `Invoke-Command`.
4. **Grid.** The window shows one row for each computer and one column for each check: Pass, Fail, Restart, Not run, Error or Offline. The tooltip of a cell and the box below the grid give the finding. The command line shows one row for each computer and check; the HTML report shows both forms.
5. **Repair.** In the window, every computer with a finding that can be repaired is ticked. **Repair ticked computers** repairs every such finding on them. On the command line, `-Repair` repairs the findings. Each check's repair runs once for all its selected computers. `-WhatIf` (or **Dry run** in the window) reports what would change. `Available` results (on-demand actions, for example the Windows Update reset) are not findings: `-Repair` skips them and the window does not run them. To run one, name its Id in `-RepairCheck`. After a real repair, the repaired checks run again in check mode, and their results replace the scan results.
6. **Report.** CSV (all rows), CSV matrix (`-matrix.csv`), HTML (matrix, summaries, all rows) and JSON. Default folder: `%windir%\Logs\WindowsRepair\ClientHealth` under SYSTEM, else `Documents\ClientHealth`.

A run with no console (SYSTEM, a ConfigMgr script or package) checks and reports. It repairs only when you give `-Repair`, and then it does not ask.

## Statuses and exit codes

| Status | Exit code | Meaning |
|---|---|---|
| Healthy | 0 | Good. |
| Repaired | 0 | The repair worked. |
| Issue | 1 | A problem was found. |
| Available | 1 | An on-demand action can run (the check finds no problem by itself, for example the Windows Update reset plan). |
| RebootRequired | 3010 | The repair worked; a restart completes it. |
| Error | 2 | The check failed. |
| RepairFailed | 2 | The repair failed. |
| NotRun | 3 | A condition stopped the check (no administrator rights, no ConfigMgr client, a script that runs only on this computer). |
| Unreachable | 4 | WinRM did not answer. |

`Invoke-ClientHealth.ps1` returns the most severe code of the last row of each computer and check, in this order: 2, 4, 3, 1, 3010, 0.

## Examples

```powershell
# List the checks that the Checks folder gives
.\Invoke-ClientHealth.ps1 -ListChecks

# Check two computers; write the CSV and HTML report
.\Invoke-ClientHealth.ps1 -ComputerName PC01, pc02.contoso.com

# Check every enabled computer in an OU and its child OUs, then pick the rows to repair in a grid
.\Invoke-ClientHealth.ps1 -SearchBase 'OU=Workstations,DC=contoso,DC=com' -Grid

# Check a group with an alternate credential; dry run of two repairs
.\Invoke-ClientHealth.ps1 -ADGroup 'Pilot Devices' -PromptCredential -Repair -RepairCheck TimeSync, RegistryPol -WhatIf

# Only some checks, with a check parameter
.\Invoke-ClientHealth.ps1 -ComputerListPath .\servers.txt -Check PendingReboot, UserProfile -CheckParameter @{ UserProfile = @{ Days = 180 } }

# The window, with the OU filled in
.\Start-ClientHealthGui.ps1 -SearchBase 'OU=Workstations,DC=contoso,DC=com'
```

As a ConfigMgr script or package program (this computer, check and report):

```
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Invoke-ClientHealth.ps1
```

## The checks

| Id | File | Check run | Repair |
|---|---|---|---|
| ConfigMgrClient | `05-ConfigMgrClient.check.ps1` | CcmExec installed, automatic, running | Set automatic and start |
| CcmCache | `06-CcmCache.check.ps1` | Items, size and free space of ccmcache (client COM API, the cache WMI classes when COM fails). Issue when removable content is over 20 GB, free space under 10%, or (when set) removable items over a count | Delete the items not marked "Persist in client cache" through the client API (items in use stay). Same calls as [ConfigMgr/Baselines/Maintenance/CCM-Cache-Cleanup](../../../ConfigMgr/Baselines/Maintenance/CCM-Cache-Cleanup/) |
| PolicyPlatform | `07-PolicyPlatform.check.ps1` | Policy Platform registration, Windows Installer state and version, cached package, install folder, services and their programs, the `root\Microsoft\PolicyPlatform` namespace, its classes and a read of up to 5 of them | `msiexec /fvomus` from the cached package (or `ccmsetup\MicrosoftPolicyPlatformSetup.msi` when its ProductCode matches), then `mofcomp ExtendedStatus.mof` when the namespace is still missing |
| PendingReboot | `10-PendingReboot.psd1` | [Get-PendingRebootStatus.ps1](../Get-PendingRebootStatus.ps1) | None (manual: restart in a maintenance window) |
| TimeSync | `20-TimeSync.psd1` | [Repair-TimeSync.ps1](../Repair-TimeSync.ps1) `-ReportOnly` | Run without `-ReportOnly` |
| SecureChannel | `30-SecureChannel.psd1` | [Repair-DomainSecureChannel.ps1](../Repair-DomainSecureChannel.ps1) | `-Repair` |
| WmiRepository | `40-WmiRepository.psd1` | [Repair-WmiRepository.ps1](../Repair-WmiRepository.ps1) `-ReportOnly` | Salvage |
| RegistryPol | `50-RegistryPol.psd1` | [Repair-RegistryPol.ps1](../Repair-RegistryPol.ps1) `-ReportOnly` | Rebuild |
| ComponentStore | `60-ComponentStore.psd1` | [Repair-ComponentStore.ps1](../Repair-ComponentStore.ps1) `-WhatIf` (`/CheckHealth`) | `/RestoreHealth` and SFC |
| UnquotedPath | `70-UnquotedPath.psd1` | [Find-UnquotedExecutablePath.ps1](../Find-UnquotedExecutablePath.ps1) | `-Fix` |
| MsvcRuntime | `65-MsvcRuntime.check.ps1` | Visual C++ runtimes per major version and architecture: several versions inside one major version (2010, 2012, 2013, 2015-2022), Add or Remove Programs against Windows Installer versions and state, missing cached packages, runtime DLLs in System32 and SysWOW64 missing or with another version than the newest registered runtime | None (report only; manual: remove stale registrations, repair with the MSI repair kit, install the current redistributable) |
| DiskSpace | `75-DiskSpace.check.ps1` | Free space of the Windows drive (`Drives = 'All'` for every fixed drive). Issue when a drive has less than 40 GB free (the space a feature update needs) or less than 20% free (a nearly full large drive wears faster and is slower); a drive passes only when it meets both. Settings: `MinFreeGB`, `MinFreePercent`, `Drives` | None (report only; manual: Disk Cleanup, client cache cleanup, stale profiles, orphaned installer files, more space) |
| OrphanedInstaller | `80-OrphanedInstaller.psd1` | [Find-OrphanedInstallerFiles.ps1](../Find-OrphanedInstallerFiles.ps1) | `-MoveTo C:\WindowsRepair\InstallerOrphans` |
| UserProfile | `90-UserProfile.psd1` | [Invoke-UserProfileCleanupRemote.ps1](../../../ConfigMgr/Baselines/Maintenance/User-Profile-Cleanup/Invoke-UserProfileCleanupRemote.ps1) `-Days 90` | `-Remove` |
| WindowsUpdateReset | `95-WindowsUpdateReset.psd1` | [Reset-WindowsUpdateComponents.ps1](../Reset-WindowsUpdateComponents.ps1) `-WhatIf` (on demand, not selected by default) | Reset |

## Add a check (drop-in)

A definition can set `ColumnTitle`, the short heading of its column in the window. Without it, the window shows `Name`.

The tool reads the Checks folder each time it starts and each time you click **Reload folder** in the window. Files are taken in name order, so a number prefix sets the column order. A file that does not load gives a warning and is skipped; two files with the same Id give a warning and the second is skipped. `*.Tests.ps1` files are skipped.

### 1. A script, as it is

Copy a script that follows the common contract into the Checks folder. Nothing else is necessary.

The contract (all WindowsRepair scripts follow it):

- Parameters: `-ComputerName` (string array), `-Credential`, `-ThrottleLimit`. Without `-ComputerName` the script runs on this computer. A script with no `-ComputerName` parameter runs only in a run on this computer; on remote targets its rows are `NotRun`.
- Output: one object for each computer with `ComputerName`, `Status`, `ExitCode` (0, 1, 2, 3, 4, 3010) and `Message`. `LogPath` and other fields are kept in the row's details.
- A report mode: a `-ReportOnly` switch, or `-WhatIf` (`SupportsShouldProcess`). A script with neither is taken as read-only and has no repair.

The tool reads the script without running it:

| Item | Value |
|---|---|
| Id and column name | The file name without the number prefix: `60-Repair-Foo.ps1` gives `Repair-Foo`. |
| Description | The `.SYNOPSIS` of the script. |
| Check run | With `-ReportOnly` if the script has it, else with `-WhatIf` if it has it, else with no parameter. |
| Repair | With no parameter, when the script has `-ReportOnly` or `-WhatIf`. |
| Dry run | With `-WhatIf` if the script has it, else the check run. |

### 2. A definition file (`.psd1`)

Use a definition when the script stays in its own folder, needs parameters, or you want another name. Give it the same base name as a drop-in script to describe that script.

```powershell
@{
    Id                = 'TimeSync'                      # Unique. Also the -Check and -CheckParameter key.
    Name              = 'Time synchronization'          # Column header.
    Description       = 'Checks the time difference and the W32Time source.'
    Kind              = 'Script'
    Script            = '..\..\Repair-TimeSync.ps1'      # Relative to the Checks folder.
    Default           = $true                           # $false: on demand, not selected by default.
    DetectsProblems   = $true                           # $false: exit code 1 means "Available", not "Issue".
    CheckParameters   = @{ ReportOnly = $true }         # Check run. Must not change the computer.
    RepairParameters  = @{}                             # Repair run. $null: no automatic repair.
    RepairDescription = 'Set the time source for the role, restart W32Time and resync.'
    ManualAction      = ''                              # Shown as the proposed fix when there is no repair.
}
```

### 3. A script-block check (`.check.ps1`)

For a check that needs no separate script. The file returns a hashtable with the same keys as a definition, `Kind = 'ScriptBlock'`, a `Settings` hashtable, and two script blocks. Each block gets the settings (with `WhatIf` set) as its only argument, runs on the target, and returns one object with `Status` (`Healthy`, `Issue`, `NotRun`, `Error`, `Repaired`, `RepairFailed`, `RebootRequired`) and `Message`. `Test` must not change anything. A `Test` result with `CanRepair = $false` turns off the repair for that row. See [05-ConfigMgrClient.check.ps1](Checks/05-ConfigMgrClient.check.ps1).

`-CheckParameter @{ <Id> = @{ ... } }` adds or replaces parameters (or settings) of a check for one run.

## Notes

- **Second hop.** In a remote run, the target cannot pass your credential to a network share. Keep repair sources and move folders on a local disk of the target.
- **Alternate credential.** It is used for WinRM and the AD search. It is not saved.
- **Cancel.** The run stops before the next check. A check that runs now finishes.
- **Proof of concept.** It is not part of a release until it passes the lab tests.
