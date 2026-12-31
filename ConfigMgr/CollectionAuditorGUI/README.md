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

When the SQL connection opens, the tool checks `sys.objects` and `sys.columns` for the objects below and logs the columns it finds. If those catalog views cannot be read, it tries `INFORMATION_SCHEMA.COLUMNS`. Queries select only columns that exist. Microsoft Learn describes what each view contains but generally does not list every column, so the tool detects the columns on the connected site.

| Data | SQL source(s) | Microsoft Learn documentation | If unavailable or the query fails |
|---|---|---|---|
| Limiting collection, built-in collections, last change and last refresh | Primary: `v_Collections` (`CollectionID`, `CollectionName`, `LimitToCollectionID`, `IsBuiltIn`, `LastChangeTime`, `LastRefreshRequest`) | Documented ([Collection views](https://learn.microsoft.com/en-us/intune/configmgr/develop/core/understand/sqlviews/collection-views-configuration-manager)) | Falls back to documented `v_Collection`; stops if neither collection view can be read |
| Collection type, member count and refresh type | `v_Collection` (`CollectionType`, `MemberCount`, `RefreshType`, `LastMemberChangeTime`, `CollID`) | Documented ([Collection views](https://learn.microsoft.com/en-us/intune/configmgr/develop/core/understand/sqlviews/collection-views-configuration-manager)) Uses corresponding columns from `v_Collections` if present; collections still missing data are marked Unknown and blocked from deletion; stops only if no collection has the value
| Collection settings | `v_CollectionSettings` (all non-binary columns found, joined by `CollectionID`) | Documented ([Collection views](https://learn.microsoft.com/en-us/intune/configmgr/develop/core/understand/sqlviews/collection-views-configuration-manager)) | Logs a warning; settings pane shows only collection times and built-in status |
| Maintenance windows | `v_ServiceWindow` | Documented ([Collection views](https://learn.microsoft.com/en-us/intune/configmgr/develop/core/understand/sqlviews/collection-views-configuration-manager)) | Logs a warning and adds a warning to the delete plan |
| Query rules | `v_CollectionRuleQuery` | Documented ([Collection views](https://learn.microsoft.com/en-us/intune/configmgr/develop/core/understand/sqlviews/collection-views-configuration-manager)) | Logs a warning; Query Rules pane stays empty |
| Active deployments | `v_DeploymentSummary` | Documented ([Application management views](https://learn.microsoft.com/en-us/intune/configmgr/develop/core/understand/sqlviews/application-management-views-configuration-manager)) | Logs a warning and adds a warning to the delete plan |
| Admin-to-collection scope assignments | Primary: `V_CategoryPermissions` joined to `v_Admins` by `AdminID` | Documented ([Security views](https://learn.microsoft.com/en-us/intune/configmgr/develop/core/understand/sqlviews/security-views-configuration-manager)) | Falls back to **undocumented** `vRBAC_Permissions`; if that also fails, deletion with admin scope stripping is blocked |
| Admin security role names | `v_SecuredScopePermissions` joined to `v_Admins` by `AdminID` (or logon name); `v_Roles` supplies role names when the scope view contains only a role ID | Documented ([Security views](https://learn.microsoft.com/en-us/intune/configmgr/develop/core/understand/sqlviews/security-views-configuration-manager)) | Logs a warning; admin assignments are still shown |
| Admin scope fallback | `vRBAC_Permissions` | **Undocumented** | Used only if the documented admin scope views fail |
| Include membership rules and exclude membership rules | First: `vSMS_CollectionDependencies`; second: `Collection_Rules` table | **Undocumented** | Uses whichever exists and can be read; if neither can be read, shows only limiting collection relationships and blocks deletion |
| Console folder paths | `vSMS_Folders` + `vFolderMembers` (`ObjectType` `5000` Device, `5001` User) | **Undocumented** | Logs a warning; Folder column stays blank |

Microsoft Learn's [Collection views](https://learn.microsoft.com/en-us/intune/configmgr/develop/core/understand/sqlviews/collection-views-configuration-manager) page says `v_Collections` can be joined by `CollectionID`, but does not specify whether that column is numeric. The tool detects the key from the returned values and logs the join:

- If `v_Collections.CollectionID` is numeric, it matches `v_Collections.SiteID` to `v_Collection.CollectionID`, and `v_Collections.CollectionID` to `v_Collection.CollID`. Community queries use `v_Collections.SiteID` as the string collection ID, such as `MCM00012` ([SCCM PowerShell](https://sccmpowershell.com/sql-all-collections-with-deployment-count)).
- Otherwise, it matches `v_Collections.CollectionID` to `v_Collection.CollectionID`.

The grid always shows the string collection ID. `LimitToCollectionID` is normally the string ID ([example](https://sccmnotes.wordpress.com/2017/08/25/finding-all-collections-that-are-ultimately-limited-by-a-collection/)); numeric values are converted through the internal-to-string collection index.

If a collection is missing its member count, collection type, or limiting collection data, the affected flags show **Unknown**, the log prints one summary line, and the delete plan blocks that collection. A null limiting collection value in a column that was read is valid for a root collection. The audit stops only if no collection has a usable value for one of these fields; the error lists the views and columns found.

Built-in collections are those with `v_Collections.IsBuiltIn` set. Collection IDs starting with `SMS` are also protected as a secondary check. If `LastChangeTime` is not available, the last-change column uses a modification-time column from `v_CollectionSettings` when one exists.

`V_CategoryPermissions` lists permissions for each object type on each collection. The tool matches its collection identifier to the audited collections and, when `CategoryTypeID` exists, uses `CategoryTypeID = 1`. Role names come from all security roles listed for that administrator in `v_SecuredScopePermissions`, because that view lists each user's security roles rather than tying them to one collection.

For include membership rules and exclude membership rules, `vSMS_CollectionDependencies` corresponds to the [`SMS_CollectionDependencies` WMI class](https://learn.microsoft.com/en-us/intune/configmgr/develop/reference/core/clients/collections/sms_collectiondependencies-server-wmi-class): `RelationshipType` `2` is an include membership rule and `3` is an exclude membership rule. Its limiting collection rows (`1`) are ignored in favor of the documented collection views. If this view is missing or cannot be read, the tool reads `Collection_Rules`: `RuleType` is `1` Direct, `2` Query, `3` Include, or `4` Exclude. Only types `3` and `4` are read. `Collection_Rules.CollectionID` joins to `v_Collection.CollID`, and `ReferencedCollectionID` is matched to the referenced collection's `CollectionID` or internal `CollID`. See the [HTMD community query](https://www.anoopcnair.com/sccm-report-include-membership-collection-rule/). Undocumented sources can change between Configuration Manager versions and are labeled **undocumented** in the log.

Microsoft Learn's [Collection evaluation](https://learn.microsoft.com/en-us/intune/configmgr/core/clients/manage/collections/collection-evaluation) page defines dependent collections: "Dependent collections are collections that the current collection limits, or that refer to the current collection using include or exclude rules." This tool refers to those references by their Configuration Manager names: **limiting collection**, **include membership rule**, and **exclude membership rule** (as in `Get-CMCollectionIncludeMembershipRule` and `Get-CMCollectionExcludeMembershipRule`).

The **Selected Collection Details** tab shows the selected collection's limiting collection and the other collections that use it as their limiting collection or reference it in include/exclude membership rules. Its inner tabs show query rules, maintenance windows defined directly on the selected collection, and collection settings.

Folder paths are displayed relative to the root (without a `DeviceCollection\` or `UserCollection\` prefix), for example `Inventory\.NET Runtimes`.

## Audit flags and incremental collection guidance

Each collection is evaluated for the flags below. Hover over a Flags cell in the grid to see the definition of each flag on that collection.

- **Built-in** -- `IsBuiltIn` is set, or the collection ID starts with `SMS`
- **Empty collection** -- `MemberCount -eq 0` ([Management insights](https://learn.microsoft.com/en-us/intune/configmgr/core/servers/manage/management-insights): "Empty Collections: Lists collections in your environment that have no members.")
- **Incremental updates** -- `RefreshType` is `4` (incremental updates) or `6` (incremental updates and scheduled updates)
- **No deployments** -- 0 rows in `v_DeploymentSummary`
- **Not used as limiting collection or by include/exclude membership rules** -- no other collection uses it as its limiting collection or references it in an include/exclude membership rule
- **Not assigned to administrative users** -- the administrative user assignments read by this tool do not include this collection
- **Cleanup candidate** -- this tool's own rule, not a Microsoft term (previously labeled `Orphaned`). The collection is not built-in, has 0 members, has 0 deployments, and is not used as a limiting collection or in an include/exclude membership rule by another collection, and all required values are known. Administrative user assignments are not considered. If deployments or include/exclude membership rules could not be read, or another collection has an unknown limiting collection, affected flags show **Unknown**.
- **Maintenance windows** -- one or more maintenance windows are defined on the collection

The banner above the grid shows the total number of incrementally updated collections against Microsoft's recommendation of **200** maximum ([Collections best practices](https://learn.microsoft.com/en-us/intune/configmgr/core/clients/manage/collections/best-practices-for-collections)) and highlights the banner if the site exceeds 200.

## What it changes (provider cmdlets only)

This tool **never writes to the SQL database**. Per Microsoft's [support policy for manual database changes](https://learn.microsoft.com/en-us/troubleshoot/mem/configmgr/setup-migrate-backup-recovery/support-policy-for-manual-database-changes), manual changes to the Configuration Manager database are not supported, and raw SQL deletes bypass SMS Provider cleanup.

All changes run in the background worker against the `"$($SiteCode):\"` drive using only Configuration Manager cmdlets verified on Microsoft Learn:

1. **Remove collection from administrative users** (checked by default): calls `Remove-CMCollectionFromAdministrativeUser -CollectionId <ID> -UserName <LogonName> -Force` (or `-UserId <AdminID>` when no logon name is present) for each unique admin scoped to a collection being deleted.
2. **Delete collections**: calls `Remove-CMCollection -Id <ID> -Force` one collection at a time, per Microsoft Learn guidance ([How to Delete a Collection](https://learn.microsoft.com/en-us/intune/configmgr/develop/core/clients/collections/how-to-delete-a-collection)). Deleting a collection in ConfigMgr also removes deployments targeted to that collection; those deployments are listed in the Delete Plan, the confirmation dialog, and the log.

### Safety rules and deletion order

- **Dry run is on by default.** Uncheck **Dry run (no changes made)** only after reviewing the **Delete Plan / Results** tab.
- **Built-in collections are always refused.** `v_Collections.IsBuiltIn` is the primary check; IDs starting with `SMS` remain protected as well.
- **Maintenance windows produce a warning, not a blocker.** The delete plan, confirmation dialog, log, and plan CSV show maintenance windows defined on the collection.
- **Missing include/exclude membership rule data blocks deletion.** If neither membership rule source can be read, the plan blocks deletion. If admin scope assignments cannot be read, deletion is blocked while **Remove collection from administrative users** is checked.
- **Collections referenced by other collections outside the plan are blocked.** This applies when another collection uses the selected collection as its limiting collection or references it in an include/exclude membership rule. Check **Also delete collections that use these as limiting collection or reference them in include/exclude membership rules** to add those non-built-in collections transitively; they are labeled `Auto-added referencing collection`.
- **Deletion order and retry rounds**: deletable collections are ordered topologically so a collection is deleted before the collections it references through its limiting collection or include/exclude membership rules. Any collection that fails is retried in up to 3 rounds, stopping early if a round makes no progress.
- **Confirmation dialog**: before running, a confirmation dialog summarizes the exact counts of collections to delete, auto-added referencing collections, blocked/skipped items, admin scope assignments to strip, targeted deployments, and maintenance windows that will be removed.

## Export

- **Export Audit CSV** writes the currently filtered audit grid to UTF-8 CSV.
- **Export Plan / Results CSV** writes the current delete plan or execution results to UTF-8 CSV.

## Tooltip sources

The tooltips use wording from the Microsoft Learn pages below. The remaining text describes how this tool uses or displays that information. **None** means Microsoft Learn has no wording for that item; the tooltip describes this tool's own behavior.

| Tooltip | Microsoft Learn source |
|---|---|
| Load Audit | [Collection views](https://learn.microsoft.com/en-us/intune/configmgr/develop/core/understand/sqlviews/collection-views-configuration-manager) |
| Cancel | None |
| Collection type filter; GridAudit: Collection Type | [SMS_Collection server WMI class](https://learn.microsoft.com/en-us/intune/configmgr/develop/reference/core/clients/collections/sms_collection-server-wmi-class)<br>[How to create collections](https://learn.microsoft.com/en-us/intune/configmgr/core/clients/manage/collections/create-collections) |
| Hide built-in collections; Flag: Built-in | [Collection views](https://learn.microsoft.com/en-us/intune/configmgr/develop/core/understand/sqlviews/collection-views-configuration-manager)<br>[Introduction to collections](https://learn.microsoft.com/en-us/intune/configmgr/core/clients/manage/collections/introduction-to-collections)<br>[Manage collections](https://learn.microsoft.com/en-us/intune/configmgr/core/clients/manage/collections/manage-collections) |
| Empty collections (0 members); Flag: Empty collection | [Management insights](https://learn.microsoft.com/en-us/intune/configmgr/core/servers/manage/management-insights) |
| Incremental updates; Flag: Incremental updates | [How to create collections](https://learn.microsoft.com/en-us/intune/configmgr/core/clients/manage/collections/create-collections) |
| No deployments; Flag: No deployments | [Application management views](https://learn.microsoft.com/en-us/intune/configmgr/develop/core/understand/sqlviews/application-management-views-configuration-manager) |
| ; Flag: Not used as limiting collection or by include/exclude membership rules | [Collection evaluation](https://learn.microsoft.com/en-us/intune/configmgr/core/clients/manage/collections/collection-evaluation) |
| ; Flag: Not assigned to administrative users | [Configure role-based administration](https://learn.microsoft.com/en-us/intune/configmgr/core/servers/deploy/configure/configure-role-based-administration) |
| Cleanup candidate; Flag: Cleanup candidate | None |
| Clear Filters | None |
| Select Filtered | None |
| Select None | None |
|  | [Remove-CMCollectionFromAdministrativeUser](https://learn.microsoft.com/en-us/powershell/module/configurationmanager/remove-cmcollectionfromadministrativeuser)<br>[Configure role-based administration](https://learn.microsoft.com/en-us/intune/configmgr/core/servers/deploy/configure/configure-role-based-administration) |
|  | [Manage collections](https://learn.microsoft.com/en-us/intune/configmgr/core/clients/manage/collections/manage-collections)<br>[Collection evaluation](https://learn.microsoft.com/en-us/intune/configmgr/core/clients/manage/collections/collection-evaluation) |
| Dry run (no changes made) | None |
| Preview Delete Plan | [Manage collections](https://learn.microsoft.com/en-us/intune/configmgr/core/clients/manage/collections/manage-collections) |
| Delete Checked | [Manage collections](https://learn.microsoft.com/en-us/intune/configmgr/core/clients/manage/collections/manage-collections)<br>[Remove-CMCollection](https://learn.microsoft.com/en-us/powershell/module/configurationmanager/remove-cmcollection) |
| Export Audit CSV | None |
| Export Plan / Results CSV | None |
| Incremental updates banner | [Best practices for collections](https://learn.microsoft.com/en-us/intune/configmgr/core/clients/manage/collections/best-practices-for-collections) |
| GridAudit: Select | [Manage collections](https://learn.microsoft.com/en-us/intune/configmgr/core/clients/manage/collections/manage-collections) |
| Header select-all check box | None |
| GridAudit: Name; GridPlan: Name | [SMS_Collection server WMI class](https://learn.microsoft.com/en-us/intune/configmgr/develop/reference/core/clients/collections/sms_collection-server-wmi-class) |
| GridAudit: Collection ID; GridDetailDependents: Collection ID; GridPlan: Collection ID | [SMS_Collection server WMI class](https://learn.microsoft.com/en-us/intune/configmgr/develop/reference/core/clients/collections/sms_collection-server-wmi-class) |
| GridAudit: Folder | [Use the Configuration Manager console](https://learn.microsoft.com/en-us/intune/configmgr/core/servers/manage/admin-console) |
| GridAudit: Member Count | [SMS_Collection server WMI class](https://learn.microsoft.com/en-us/intune/configmgr/develop/reference/core/clients/collections/sms_collection-server-wmi-class) |
| GridAudit: Refresh Type | [Set-CMCollection](https://learn.microsoft.com/en-us/powershell/module/configurationmanager/set-cmcollection)<br>[How to create collections](https://learn.microsoft.com/en-us/intune/configmgr/core/clients/manage/collections/create-collections) |
| GridAudit: Last Re-evaluated | [Collection views](https://learn.microsoft.com/en-us/intune/configmgr/develop/core/understand/sqlviews/collection-views-configuration-manager) |
| GridAudit: Last Changed | [Collection views](https://learn.microsoft.com/en-us/intune/configmgr/develop/core/understand/sqlviews/collection-views-configuration-manager) |
| GridAudit: Limiting collection | [How to create collections](https://learn.microsoft.com/en-us/intune/configmgr/core/clients/manage/collections/create-collections) |
| GridAudit: Deployments | [Application management views](https://learn.microsoft.com/en-us/intune/configmgr/develop/core/understand/sqlviews/application-management-views-configuration-manager)<br>[Manage collections](https://learn.microsoft.com/en-us/intune/configmgr/core/clients/manage/collections/manage-collections) |
| GridAudit: Assigned Administrative Users | [Configure role-based administration](https://learn.microsoft.com/en-us/intune/configmgr/core/servers/deploy/configure/configure-role-based-administration)<br>[Fundamentals of role-based administration](https://learn.microsoft.com/en-us/intune/configmgr/core/understand/fundamentals-of-role-based-administration) |
| GridAudit: Referencing Collections; GridDetailDependents: Referencing Collection; GridDetailDependents: Limiting collection / Membership rule | [Collection evaluation](https://learn.microsoft.com/en-us/intune/configmgr/core/clients/manage/collections/collection-evaluation)<br>[How to create collections](https://learn.microsoft.com/en-us/intune/configmgr/core/clients/manage/collections/create-collections) |
| GridAudit: Maintenance Windows; Flag: Maintenance windows | [Use maintenance windows](https://learn.microsoft.com/en-us/intune/configmgr/core/clients/manage/collections/use-maintenance-windows)<br>[SMS_Collection server WMI class](https://learn.microsoft.com/en-us/intune/configmgr/develop/reference/core/clients/collections/sms_collection-server-wmi-class) |
| GridAudit: Flags | None |
| GridDetailAdmins: Windows Account | [Security views](https://learn.microsoft.com/en-us/intune/configmgr/develop/core/understand/sqlviews/security-views-configuration-manager)<br>[Configure role-based administration](https://learn.microsoft.com/en-us/intune/configmgr/core/servers/deploy/configure/configure-role-based-administration) |
| GridDetailAdmins: AdminID | [Security views](https://learn.microsoft.com/en-us/intune/configmgr/develop/core/understand/sqlviews/security-views-configuration-manager) |
| GridDetailAdmins: Security Role | [Fundamentals of role-based administration](https://learn.microsoft.com/en-us/intune/configmgr/core/understand/fundamentals-of-role-based-administration)<br>[Security views](https://learn.microsoft.com/en-us/intune/configmgr/develop/core/understand/sqlviews/security-views-configuration-manager) |
| GridDetailDeployments: Deployment Name | [Application management views](https://learn.microsoft.com/en-us/intune/configmgr/develop/core/understand/sqlviews/application-management-views-configuration-manager) |
| GridDetailDeployments: Type | [Application management views](https://learn.microsoft.com/en-us/intune/configmgr/develop/core/understand/sqlviews/application-management-views-configuration-manager) |
| GridDetailDeployments: Purpose | [Deploy applications](https://learn.microsoft.com/en-us/intune/configmgr/apps/deploy-use/deploy-applications) |
| GridDetailDeployments: Deployment Time | [Application management views](https://learn.microsoft.com/en-us/intune/configmgr/develop/core/understand/sqlviews/application-management-views-configuration-manager) |
| GridDetailQueries: Rule Name | [How to create collections](https://learn.microsoft.com/en-us/intune/configmgr/core/clients/manage/collections/create-collections) |
| GridDetailQueries: WQL Query | [Collection views](https://learn.microsoft.com/en-us/intune/configmgr/develop/core/understand/sqlviews/collection-views-configuration-manager)<br>[How to create collections](https://learn.microsoft.com/en-us/intune/configmgr/core/clients/manage/collections/create-collections) |
| GridDetailWindows: Name | [Use maintenance windows](https://learn.microsoft.com/en-us/intune/configmgr/core/clients/manage/collections/use-maintenance-windows) |
| GridDetailWindows: Description | [Collection views](https://learn.microsoft.com/en-us/intune/configmgr/develop/core/understand/sqlviews/collection-views-configuration-manager) |
| GridDetailWindows: Start Time | [Collection views](https://learn.microsoft.com/en-us/intune/configmgr/develop/core/understand/sqlviews/collection-views-configuration-manager)<br>[Use maintenance windows](https://learn.microsoft.com/en-us/intune/configmgr/core/clients/manage/collections/use-maintenance-windows) |
| GridDetailWindows: Duration | [Use maintenance windows](https://learn.microsoft.com/en-us/intune/configmgr/core/clients/manage/collections/use-maintenance-windows) |
| GridDetailWindows: Enabled | None |
| GridDetailSettings: Setting; GridDetailSettings: Value | [Collection views](https://learn.microsoft.com/en-us/intune/configmgr/develop/core/understand/sqlviews/collection-views-configuration-manager) |
| GridPlan: # | [How to Delete a Collection](https://learn.microsoft.com/en-us/intune/configmgr/develop/core/clients/collections/how-to-delete-a-collection) |
| GridPlan: Source | [Manage collections](https://learn.microsoft.com/en-us/intune/configmgr/core/clients/manage/collections/manage-collections) |
| GridPlan: Administrative Users to Remove | [Remove-CMCollectionFromAdministrativeUser](https://learn.microsoft.com/en-us/powershell/module/configurationmanager/remove-cmcollectionfromadministrativeuser)<br>[Configure role-based administration](https://learn.microsoft.com/en-us/intune/configmgr/core/servers/deploy/configure/configure-role-based-administration) |
| GridPlan: Deployments Removed | [Manage collections](https://learn.microsoft.com/en-us/intune/configmgr/core/clients/manage/collections/manage-collections) |
| GridPlan: Warnings | [Use maintenance windows](https://learn.microsoft.com/en-us/intune/configmgr/core/clients/manage/collections/use-maintenance-windows)<br>[Manage collections](https://learn.microsoft.com/en-us/intune/configmgr/core/clients/manage/collections/manage-collections) |
| GridPlan: Blockers | [Manage collections](https://learn.microsoft.com/en-us/intune/configmgr/core/clients/manage/collections/manage-collections) |
| GridPlan: Status | None |
| Flag: Unknown (Member count) | None |
| Flag: Unknown (Collection type) | None |
| Flag: Unknown (Collection ID) | None |
| Flag: Unknown (Limiting collection) | None |
| Flag: Unknown (References) | None |
| Flag: Unknown (Deployments) | None |
| Flag: Unknown (Administrative users) | None |
| Flag: Unknown (Cleanup candidate) | None |

## Connection discovery

Startup prefill runs in the background, imports the `ConfigurationManager` module (timed and logged), and uses the launching session's site drive or the drive created by the import. If no site drive exists, provider discovery checks `APP_PACKAGER_CM_PROVIDER`, `SUITE_CM_PROVIDER`, and the console's saved connection in the registry (`HKCU:\Software\Microsoft\ConfigMgr10\AdminUI\MRU\<n>` `ServerName`, then `HKLM:\SOFTWARE\WOW6432Node\Microsoft\ConfigMgr10\AdminUI\Connection` and `HKLM:\SOFTWARE\Microsoft\ConfigMgr10\AdminUI\Connection` `Server`). It never falls back to the local computer name.

## Permissions needed

- **Read-only SQL access** (`SELECT` on the views above) on the ConfigMgr site database for auditing.
- **ConfigMgr administrative permissions** able to modify administrative users / security scopes (`Remove-CMCollectionFromAdministrativeUser`) and delete device/user collections (`Remove-CMCollection`), such as Full Administrator or a custom role with **Modify** on Security/Administrative Users and **Delete** on Collections.

## Verification status

This proof of concept has not been run on Windows, on Windows PowerShell 5.1, or against a live ConfigMgr site. Non-UI logic (audit flagging, deletion order, retry rounds, refusal rules, plan building, CSV export, adaptive SQL columns, SQL fallback handling, provider discovery, and XAML parsing) was tested with mocks on Linux.
