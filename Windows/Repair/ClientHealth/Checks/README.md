# Checks

One file for each check of [ClientHealth](../). The tool reads this folder at each start. Add a file to add a check and a column; remove it to drop the check. The file name sets the column order. The parent [README](../README.md) describes the checks and the file formats.

| File | Column in the window |
|---|---|
| `05-ConfigMgrClient.check.ps1` | CM Client Svc |
| `06-CcmCache.check.ps1` | CCMCache |
| `07-PolicyPlatform.check.ps1` | MPP |
| `10-PendingReboot.psd1` | Pending Restart |
| `20-TimeSync.psd1` | Time Sync |
| `30-SecureChannel.psd1` | Domain Secure Channel |
| `40-WmiRepository.psd1` | WMI Repo |
| `50-RegistryPol.psd1` | Registry.pol |
| `60-ComponentStore.psd1` | Component Store |
| `65-MsvcRuntime.check.ps1` | MSVC Runtimes |
| `70-UnquotedPath.psd1` | Unquoted Paths |
| `75-DiskSpace.check.ps1` | Disk Space |
| `80-OrphanedInstaller.psd1` | Orphaned Installers |
| `90-UserProfile.psd1` | Stale Profiles |
| `95-WindowsUpdateReset.psd1` | WSUS Cache |
