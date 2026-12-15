# Windows Repair

Small scripts that each repair or check one part of Windows on clients and servers. Each one runs in two ways:

- **On this computer**, with no `-ComputerName`. This is the form for a ConfigMgr script, a package program or a task sequence Run Command Line step under the SYSTEM account. When a 32-bit PowerShell starts the script on a 64-bit Windows (a package program does), the script starts the 64-bit PowerShell and returns its exit code.
- **On remote computers**, with `-ComputerName`. Give a short name, NetBIOS name, FQDN or IP address, one or more, or send them through the pipeline. A `-ComputerName` or pipeline list that is empty stops the script with exit code 3; it does not run on this computer. An FQDN is this computer only when it is the FQDN of this computer. The script runs on each computer through PowerShell remoting (WinRM, `Invoke-Command`), with `-Credential` and `-ThrottleLimit` (default 32).

| Script | What it does | Changes by default |
|---|---|---|
| [Get-PendingRebootStatus.ps1](Get-PendingRebootStatus.ps1) | Reports whether a restart is pending, and why: Component Based Servicing, Windows Update, pending file renames, a computer rename, a domain join, the ConfigMgr client. Gives the uptime. | Never (read-only) |
| [Repair-RegistryPol.ps1](Repair-RegistryPol.ps1) | Reads the whole Group Policy `Registry.pol` file (header and each entry). A corrupt file is backed up and deleted, then `gpupdate /force` applies policy again. When `gpupdate` fails or writes a corrupt file, the backup is restored. Local policy settings are not rebuilt by `gpupdate`: ConfigMgr writes its Windows Update settings again at the next scan, and the backup keeps the old file. Starts the ConfigMgr policy and update scan cycles after the rebuild. | Yes, only when the file is corrupt. `-ReportOnly` to check only. |
| [Reset-WindowsUpdateComponents.ps1](Reset-WindowsUpdateComponents.ps1) | Removes the BITS jobs, stops BITS, wuauserv and cryptsvc, deletes `qmgr*.dat`, renames `SoftwareDistribution` and `catroot2`, starts the services and a ConfigMgr update scan. `-ResetServiceSecurity` sets the default BITS and wuauserv security. | Yes. `-WhatIf` to see the plan. Stops when an update installation is in progress (`-Force` to run anyway). |
| [Repair-WmiRepository.ps1](Repair-WmiRepository.ps1) | Runs `winmgmt /verifyrepository` and test queries. Backs up and salvages an inconsistent repository. `-RecompileMofs` registers the WMI DLLs and compiles the MOF files again. `-AllowReset` permits `/resetrepository` as the last step. `-RepairConfigMgrClient` starts `ccmrepair.exe`. Never deletes the repository folder. | Yes, salvage only when inconsistent. `-ReportOnly` to check only. |
| [Repair-ComponentStore.ps1](Repair-ComponentStore.ps1) | `DISM /CheckHealth`, `/RestoreHealth` (with a WIM, ESD, ISO or folder source, the matching edition index picked for you), then `sfc /scannow` with the result read from `CBS.log`. | Yes. `-ScanOnly` for `/ScanHealth` only. |
| [Repair-DomainSecureChannel.ps1](Repair-DomainSecureChannel.ps1) | Checks the computer's secure channel with `nltest /sc_query`. `-Repair` runs `nltest /sc_reset`, then `Test-ComputerSecureChannel -Repair` when `-DomainCredential` is given. | No. `-Repair` to repair. |
| [Find-OrphanedInstallerFiles.ps1](Find-OrphanedInstallerFiles.ps1) | Finds `.msi` and `.msp` files in `%windir%\Installer` that no product or patch uses (Windows Installer API and registry together), and packages that are in use but missing. `-MoveTo` moves the orphans out with a CSV manifest. The script limits a move folder that it creates to Administrators and SYSTEM. `-RestoreFrom` moves the files back, only from the folder of the manifest to `.msi` and `.msp` files in `%windir%\Installer`. Never deletes a file. | No. `-MoveTo` to move. |
| [Find-UnquotedExecutablePath.ps1](Find-UnquotedExecutablePath.ps1) | Finds unquoted program paths with spaces (CWE-428) and missing program files in services, scheduled tasks, Uninstall strings (HKLM and each user), `shell\*\command` values (HKLM classes and each user's classes), Run and RunOnce keys, and Active Setup. Marks a finding Critical when a file that Windows would run in place of the intended one already exists. | No. `-Fix` adds quotes (with a JSON backup); `-RestoreFrom` undoes it. |
| [Repair-TimeSync.ps1](Repair-TimeSync.ps1) | Measures the time difference with `w32tm /stripchart`, then sets the source for the role: the domain hierarchy on members, a manual peer list on the PDC emulator (only with `-NtpServer`) and on workgroup computers. Other domain computers do not use `-NtpServer`. Restarts W32Time and resyncs. | Yes, when the time or the source is wrong. `-ReportOnly` to check only. |

**[ClientHealth/](ClientHealth/)** runs these checks on many computers at once (names, a list file, an AD group or an OU), shows the result as a grid, and repairs the rows that you select. Command line and window. Add a script to `ClientHealth/Checks` to add a check.

The user profile cleanup is in [ConfigMgr/Baselines/Maintenance/User-Profile-Cleanup/](../../ConfigMgr/Baselines/Maintenance/User-Profile-Cleanup/). Its `Invoke-UserProfileCleanupRemote.ps1` runs it on remote computers in the same way.

## Common behavior

| Item | Behavior |
|---|---|
| Output | One object for each computer: `ComputerName`, `Status`, `ExitCode`, `Message`, `LogPath`, and the fields of the script. |
| Log | CMTrace format on each target: `%windir%\CCM\Logs\<ScriptName>.log` when the ConfigMgr client is installed, else `%windir%\Logs\WindowsRepair\<ScriptName>.log`. The script name has no hyphen, for example `RepairWmiRepository.log`. Rolls over to `.lo_` at 2 MB. `-LogPath` sets another file. |
| Backups | In the `Backup` folder next to the log. |
| `-WhatIf` | Every script that changes something accepts `-WhatIf`. The script runs its checks and reports what it would change. |
| Administrator rights | The checks of `Get-PendingRebootStatus.ps1` need none. A repair needs them; without them the script returns exit code 3. |

## Exit codes

| Code | Meaning |
|---|---|
| 0 | Good, or the repair worked. |
| 1 | A problem was found and not changed (report-only, `-WhatIf`, or a switch is necessary). For `Get-PendingRebootStatus.ps1`: a restart is pending. |
| 2 | The repair failed, or an error stopped the script. |
| 3 | Not run: no administrator rights, or a condition of the script stops it (for example not a domain member, an installation in progress, or an empty computer list). |
| 4 | A remote computer did not answer (WinRM). |
| 3010 | The repair worked. A restart is necessary to complete it (`Repair-ComponentStore.ps1`). |

With more than one computer, the script returns the code with the highest severity, in this order: 2, 4, 3, 1, 3010, 0.

## Examples

```powershell
# Check a list of servers for a pending restart
Get-Content .\servers.txt | .\Get-PendingRebootStatus.ps1 | Where-Object RebootPending | Format-Table ComputerName, Reasons

# Repair WMI on two clients, then repair their ConfigMgr client
.\Repair-WmiRepository.ps1 -ComputerName PC01, pc02.contoso.com -RecompileMofs -RepairConfigMgrClient

# Unquoted paths on this computer, highest severity first
(.\Find-UnquotedExecutablePath.ps1).Findings | Sort-Object { @('Critical','High','Medium','Low','Info').IndexOf($_.Severity) } | Format-Table Severity, Source, Location, Value

# Repair the component store from an ISO that is already on the server
.\Repair-ComponentStore.ps1 -ComputerName SRV01 -Source 'C:\Temp\Server2025.iso' -LimitAccess
```

As a ConfigMgr script or package program, run the script with no `-ComputerName`, for example:

```
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Repair-RegistryPol.ps1
```

## Notes

- **Second hop.** In a remote run, the target cannot pass your credential to a network share. Put a repair source (`Repair-ComponentStore.ps1 -Source`) or a move folder (`Find-OrphanedInstallerFiles.ps1 -MoveTo`) on a local disk of the target.
- **Broken trust.** When the secure channel is broken, a domain account cannot connect. Use `-Credential COMPUTER\Administrator` with `Repair-DomainSecureChannel.ps1`. Under SYSTEM, the script can use only `nltest /sc_reset`. A time difference of more than 5 minutes also stops Kerberos: run `Repair-TimeSync.ps1` first.
- **BITS jobs in a remote session.** The BITS cmdlets can fail in a WinRM session. `Reset-WindowsUpdateComponents.ps1` then uses `bitsadmin /reset /allusers`, and logs a warning when that fails too.
- **Local Group Policy.** `Repair-RegistryPol.ps1` keeps only the domain settings when it rebuilds the machine file. Settings made in `gpedit.msc` are in the backup copy.
- **Unquoted path fixes.** `Find-UnquotedExecutablePath.ps1 -Fix` adds quotes only when the program path names an existing file. It does not change scheduled tasks, values that it cannot read with certainty, or per-user values that use an environment variable. A service reads its new `ImagePath` at its next start.
