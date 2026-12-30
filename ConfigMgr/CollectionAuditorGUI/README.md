# CollectionAuditorGUI

Proof of concept: a Windows PowerShell 5.1 WPF window for auditing Configuration Manager collections via read-only SQL and performing mass cleanup through Configuration Manager provider cmdlets.

It is designed for site admins cleaning up other people's collections without waiting on the Configuration Manager console to strip security-principal scope assignments or delete collections one by one.

## Files

- `Start-CollectionAuditorGui.ps1` -- WPF host, background runspace worker, read-only SQL queries, audit flagging, delete planner, and provider cleanup executor.
- `CollectionAuditorWindow.xaml` -- WPF window layout.

## Running it

Launch from a machine with the Configuration Manager console installed:

```powershell
.\Start-CollectionAuditorGui.ps1
```

If PowerShell is running in MTA mode, the script relaunches itself in `-STA` mode and passes any existing site drive from the launching session into the STA process.

Live logs appear in the **Log** tab while a run is active and are also written directly by the background worker to `%TEMP%\CollectionAuditorGui.log`. Long-running steps log a warning after 60 seconds, and **Cancel** stops the active runspace.

## What it reads (SQL only, read-only)

Loading the audit grid never calls ConfigMgr collection cmdlets (`Get-CMCollection` / `Get-CMDeviceCollection`). Every read is a read-only `SELECT` against the site database with explicit timeouts (`Connect Timeout=15`, `CommandTimeout=600`).

| Data | SQL View(s) | Confirmed on Microsoft Learn? | If the query fails |
|------|-------------|-------------------------------|--------------------|
| Collections, type, member count, refresh type, last refresh / member change, limiting collection | `v_Collection` | Yes ([Collection views](https://learn.microsoft.com/en-us/intune/configmgr/develop/core/understand/sqlviews/collection-views-configuration-manager)) | Retries without `LastRefreshTime` if that column is missing; otherwise stops and logs the error |
| Query rules | `v_CollectionRuleQuery` | Yes ([Collection views](https://learn.microsoft.com/en-us/intune/configmgr/develop/core/understand/sqlviews/collection-views-configuration-manager)) | Logs a warning; Query Rules pane stays empty |
| Active deployments | `v_DeploymentSummary` | Yes ([Application management views](https://learn.microsoft.com/en-us/intune/configmgr/develop/core/understand/sqlviews/application-management-views-configuration-manager)) | Logs a warning; deployment counts stay 0 |
| Collection dependencies (Limiting, Include, Exclude) | `vSMS_CollectionDependencies` | Not listed on the Learn SQL views page; mirrors the documented [`SMS_CollectionDependencies` WMI class](https://learn.microsoft.com/en-us/intune/configmgr/develop/reference/core/clients/collections/sms_collectiondependencies-server-wmi-class) (`RelationshipType`: `1` Limiting, `2` Include, `3` Exclude) | Logs a warning and falls back to deriving Limiting relationships from `v_Collection.LimitToCollectionID` (Include/Exclude links will not be shown) |
| RBAC admin-to-collection scope assignments | Primary: `vRBAC_Permissions` + `v_Admins` (`CategoryTypeID = 1`). Fallback: `V_CategoryPermissions` + `v_Admins` (`CategoryTypeID = 1`) | `v_Admins` and `V_CategoryPermissions` are confirmed on Learn ([Security views](https://learn.microsoft.com/en-us/intune/configmgr/develop/core/understand/sqlviews/security-views-configuration-manager)). `vRBAC_Permissions` is not listed on that Learn page | Falls back from `vRBAC_Permissions` to `V_CategoryPermissions` + `v_Admins`; if both fail, logs a warning and admin counts stay 0 |
| Console folder paths | `vSMS_Folders` + `vFolderMembers` (`ObjectType` `5000` Device, `5001` User) | Not listed on the Learn SQL views pages | Logs a warning; Folder column stays blank |

Folder paths are displayed relative to the root (without a `DeviceCollection\` or `UserCollection\` prefix), for example `Inventory\.NET Runtimes`.

## Audit flags and incremental collection guidance

Each collection is evaluated for:

- **Empty** -- `MemberCount -eq 0`
- **Incremental enabled** -- `RefreshType` is `4` (Incremental) or `6` (Incremental + Periodic)
- **No deployments** -- 0 rows in `v_DeploymentSummary`
- **No dependents** -- 0 collections that limit to, include, or exclude it
- **Not referenced by any admin** -- 0 admin users scoped to it
- **Looks orphaned** -- not built-in (`SMS*`), empty, no deployments, and no dependents

The banner above the grid shows the total number of incrementally updated collections against Microsoft's recommendation of **200** maximum ([Collections best practices](https://learn.microsoft.com/en-us/intune/configmgr/core/clients/manage/collections/best-practices-for-collections)) and highlights the banner if the site exceeds 200.

## What it changes (provider cmdlets only)

This tool **never writes to the SQL database**. Per Microsoft's [support policy for manual database changes](https://learn.microsoft.com/en-us/troubleshoot/mem/configmgr/setup-migrate-backup-recovery/support-policy-for-manual-database-changes), manual changes to the Configuration Manager database are not supported, and raw SQL deletes bypass SMS Provider cleanup.

All changes run in the background worker against the `"$($SiteCode):\"` drive using only Configuration Manager cmdlets verified on Microsoft Learn:

1. **Strip admin scope assignments** (checked by default): calls `Remove-CMCollectionFromAdministrativeUser -CollectionId <ID> -UserName <LogonName> -Force` (or `-UserId <AdminID>` when no logon name is present) for each unique admin scoped to a collection being deleted.
2. **Delete collections**: calls `Remove-CMCollection -Id <ID> -Force` one collection at a time, per Microsoft Learn guidance ([How to Delete a Collection](https://learn.microsoft.com/en-us/intune/configmgr/develop/core/clients/collections/how-to-delete-a-collection)). Deleting a collection in ConfigMgr also removes deployments targeted to that collection; those deployments are listed in the Delete Plan, the confirmation dialog, and the log.

### Safety rules and dependency ordering

- **Dry run is on by default.** Uncheck **Dry run (no changes made)** only after reviewing the **Delete Plan / Results** tab.
- **Built-in collections (`SMS*`) are always refused.**
- **External dependents block deletion** unless **Include external dependent collections** is explicitly checked, in which case non-built-in external dependents are transitively added to the plan and labeled `Auto-added dependent`.
- **Dependency ordering and retry rounds**: deletable collections are ordered topologically so dependents are deleted before the collections they depend on. Any collection that fails is retried in up to 3 rounds, stopping early if a round makes no progress.
- **Confirmation dialog**: before running, a confirmation dialog summarizes the exact counts of collections to delete, auto-added external dependents, blocked/skipped items, admin scope assignments to strip, and targeted deployments that will be removed.

## Export

- **Export Audit CSV** writes the currently filtered audit grid to UTF-8 CSV.
- **Export Plan / Results CSV** writes the current delete plan or execution results to UTF-8 CSV.

## Connection discovery

Startup prefill runs in the background, imports the `ConfigurationManager` module (timed and logged), and uses the launching session's site drive or the drive created by the import. If no site drive exists, provider discovery checks `APP_PACKAGER_CM_PROVIDER`, `SUITE_CM_PROVIDER`, and the console's saved connection in the registry (`HKCU:\Software\Microsoft\ConfigMgr10\AdminUI\MRU\<n>` `ServerName`, then `HKLM:\SOFTWARE\WOW6432Node\Microsoft\ConfigMgr10\AdminUI\Connection` and `HKLM:\SOFTWARE\Microsoft\ConfigMgr10\AdminUI\Connection` `Server`). It never falls back to the local computer name.

## Permissions needed

- **Read-only SQL access** (`SELECT` on the views above) on the ConfigMgr site database for auditing.
- **ConfigMgr administrative permissions** able to modify administrative users / security scopes (`Remove-CMCollectionFromAdministrativeUser`) and delete device/user collections (`Remove-CMCollection`), such as Full Administrator or a custom role with **Modify** on Security/Administrative Users and **Delete** on Collections.

## Verification status

This proof of concept has not been run on Windows, on Windows PowerShell 5.1, or against a live ConfigMgr site. Non-UI logic (audit flagging, dependency ordering, retry rounds, refusal rules, plan building, CSV export, SQL fallback handling, provider discovery, and XAML parsing) was tested with mocks on Linux.
