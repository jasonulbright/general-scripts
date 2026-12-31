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

## SQL sources

**Verified:** All of these objects were present on a production Configuration Manager current branch site (Dec 2026).

Every query is a read-only `SELECT`. Microsoft does not support changes to the schema, structure, views, or objects in the site database made outside the SDK or the Configuration Manager product; see [Support policies for manual database changes](https://learn.microsoft.com/en-us/troubleshoot/mem/configmgr/setup-migrate-backup-recovery/support-policy-for-manual-database-changes).

At connect time, the auditor detects available objects and columns through `sys.objects` and `sys.columns`, and logs the columns it finds. If those catalog views cannot be read, it tries `INFORMATION_SCHEMA.COLUMNS`. Only columns that exist are selected. Where alternative column names are separated by "or", the first one found is used.

| Object | Used for | Documentation | Primary or fallback | Columns read |
|---|---|---|---|---|
| `v_Collections` | Limiting collection, built-in collections, last change, and last re-evaluation; string and internal collection IDs | Documented ([Collection views](https://learn.microsoft.com/en-us/intune/configmgr/develop/core/understand/sqlviews/collection-views-configuration-manager)) | Primary | `CollectionID`, `SiteID`, `CollID`, `CollectionName` or `Name`, `CollectionType`, `MemberCount`, `RefreshType`, `LastChangeTime`, `LastRefreshRequest`, `LastRefreshTime`, `LastMemberChangeTime`, `LimitToCollectionID`, `LimitToCollectionName`, `IsBuiltIn` |
| `v_Collection` | Collection type, member count, refresh type, and last member change; supplies missing collection data | Documented ([Collection views](https://learn.microsoft.com/en-us/intune/configmgr/develop/core/understand/sqlviews/collection-views-configuration-manager)) | Primary for collection type, member count, and refresh type; fallback for other collection data if v_Collections cannot be read | `CollectionID`, `CollID`, `Name` or `CollectionName`, `CollectionType`, `MemberCount`, `RefreshType`, `LastMemberChangeTime`, `LastRefreshTime`, `LimitToCollectionID`, `LimitToCollectionName`, `IsBuiltIn` |
| `v_CollectionSettings` | Collection settings, joined by CollectionID | Documented ([Collection views](https://learn.microsoft.com/en-us/intune/configmgr/develop/core/understand/sqlviews/collection-views-configuration-manager)) | Primary | All columns found, excluding binary, varbinary, image, timestamp, and rowversion columns |
| `v_ServiceWindow` | Maintenance windows defined directly on a collection | Documented ([Collection views](https://learn.microsoft.com/en-us/intune/configmgr/develop/core/understand/sqlviews/collection-views-configuration-manager)) | Primary | `CollectionID`, `Name` or `ServiceWindowName` or `WindowName`, `Description`, `StartTime`, `Duration`, `IsEnabled`, `ServiceWindowType` |
| `v_CollectionRuleQuery` | Query rules, including detection of scheduled collections without query, include, or exclude membership rules | Documented ([Collection views](https://learn.microsoft.com/en-us/intune/configmgr/develop/core/understand/sqlviews/collection-views-configuration-manager)) | Primary | `CollectionID`, `RuleName` or `Name` or `QueryName`, `QueryExpression` or `Query` |
| `v_DeploymentSummary` | Active deployments | Documented ([Application management views](https://learn.microsoft.com/en-us/intune/configmgr/develop/core/understand/sqlviews/application-management-views-configuration-manager)) | Primary | `CollectionID`, `SoftwareName` or `DeploymentName` or `Name`, `FeatureType`, `DeploymentIntent`, `DeploymentTime`, `AssignmentID`, `OfferID`, `PackageID` |
| `V_CategoryPermissions` | Collections assigned to administrative users (CategoryTypeID = 1) | Documented ([Security views](https://learn.microsoft.com/en-us/intune/configmgr/develop/core/understand/sqlviews/security-views-configuration-manager)) | Primary | `AdminID`, `CollectionID` or `CategoryID` or `ScopeID`, `CategoryTypeID` |
| `v_Admins` | Administrative users' Windows accounts | Documented ([Security views](https://learn.microsoft.com/en-us/intune/configmgr/develop/core/understand/sqlviews/security-views-configuration-manager)) | Primary | `AdminID`, `LogonName` or `UserName` or `Name` |
| `v_SecuredScopePermissions` | Security roles of each administrative user | Documented ([Security views](https://learn.microsoft.com/en-us/intune/configmgr/develop/core/understand/sqlviews/security-views-configuration-manager)) | Primary | `AdminID`, `LogonName` or `UserName`, `RoleName`, `RoleID` |
| `v_Roles` | Security role names for role IDs in v_SecuredScopePermissions | Documented ([Security views](https://learn.microsoft.com/en-us/intune/configmgr/develop/core/understand/sqlviews/security-views-configuration-manager)) | Primary | `RoleID` or `ID`, `RoleName` or `Name` |
| `vRBAC_Permissions` | Collections assigned to administrative users and their security roles | Undocumented | Fallback if v_Admins or V_CategoryPermissions cannot be read, or if V_CategoryPermissions returns collection permissions but none match | `CollectionID` or `CategoryID`, `AdminID`, `LogonName`, `RoleName`, `CategoryTypeID` |
| `vSMS_CollectionDependencies` | Include membership rules (RelationshipType = 2) and exclude membership rules (RelationshipType = 3) | Undocumented | Primary | `SourceCollectionID`, `DependentCollectionID`, `RelationshipType` |
| `Collection_Rules` | Include membership rules (RuleType = 3) and exclude membership rules (RuleType = 4) | Undocumented | Fallback if vSMS_CollectionDependencies is missing, unreadable, or contains unmatched rules | `CollectionID`, `ReferencedCollectionID`, `RuleType` |
| `vSMS_Folders` | Console folders for device collections and user collections (ObjectType 5000 and 5001) | Undocumented | Primary | `ContainerNodeID` or `FolderID`, `ParentContainerNodeID` or `ParentFolderID`, `ObjectType`, `Name` or `FolderName` |
| `vFolderMembers` | Collections stored in each console folder | Undocumented | Primary | `InstanceKey` or `CollectionID`, `ContainerNodeID` or `FolderID`, `ObjectType` |

### Joining v_Collections and v_Collection

The two views are read separately and combined in the auditor. The join is detected at runtime from the returned values and written to the log.

- When `v_Collections.CollectionID` is numeric, `v_Collections.SiteID` contains the string collection ID (for example, `ABC00012`) and `v_Collections.CollectionID` contains the internal numeric key. `v_Collections.SiteID` is matched to `v_Collection.CollectionID`. `v_Collections.CollectionID` is also matched to `v_Collection.CollID`, and is used to get the string ID if `SiteID` is unavailable.
- Otherwise, `v_Collections.CollectionID` is matched to `v_Collection.CollectionID`.

If the identifiers in the two views conflict, the collection is marked **Unknown** and blocked from deletion. The grid always shows the string collection ID. Numeric `LimitToCollectionID` values are converted to string collection IDs through the internal keys.

### Check your site

Run this query in SQL Server Management Studio against the site database. A NULL column means the object is missing.

```sql
SELECT n.ObjectName,
       c.name AS ColumnName,
       TYPE_NAME(c.user_type_id) AS DataType
FROM (VALUES
    (1, N'v_Collections'),
    (2, N'v_Collection'),
    (3, N'v_CollectionSettings'),
    (4, N'v_ServiceWindow'),
    (5, N'v_CollectionRuleQuery'),
    (6, N'v_DeploymentSummary'),
    (7, N'V_CategoryPermissions'),
    (8, N'v_Admins'),
    (9, N'v_SecuredScopePermissions'),
    (10, N'v_Roles'),
    (11, N'vRBAC_Permissions'),
    (12, N'vSMS_CollectionDependencies'),
    (13, N'Collection_Rules'),
    (14, N'vSMS_Folders'),
    (15, N'vFolderMembers')
) AS n (SortOrder, ObjectName)
LEFT JOIN sys.columns AS c
    ON c.object_id = OBJECT_ID(N'dbo.' + n.ObjectName)
ORDER BY n.SortOrder, c.column_id;
```

### Reading details

Loading the audit grid never calls ConfigMgr collection cmdlets (`Get-CMCollection` / `Get-CMDeviceCollection`). SQL timeouts are `Connect Timeout=15` and `CommandTimeout=600`.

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
- **Scheduled full update without query or include/exclude rules** -- a device or user collection whose `RefreshType` is `2` (Periodic) or `6` (Periodic + Incremental) and that has no query membership rules, include membership rules, or exclude membership rules. This includes collections with only direct membership rules and collections with no membership rules. Being another collection's limiting collection, or being referenced by another collection's include or exclude membership rule, does not change this flag. Built-in collections never get this flag. Use the **Scheduled full update without query or include/exclude rules** filter to show only these collections. The selected collection details show whether the flag applies. Query rules come from the documented `v_CollectionRuleQuery.CollectionID`; include and exclude membership rules come from the include/exclude source already used by the audit, during the same SQL load. If either source cannot be read and no such rule is known for the collection, the collection is not flagged and its details show Unknown.
- **Query rules without incremental or scheduled updates** -- a device or user collection with at least one query membership rule in ~v_CollectionRuleQuery~ and ~RefreshType~ 1 (Manual). Neither **Use incremental updates for this collection** nor **Schedule a full update on this collection** is enabled. Built-in collections are never flagged. If query rules cannot be read, the collection is not flagged, and Manual collections show Unknown for this flag in their details. Use the **Query rules without incremental or scheduled updates** filter to show only these collections. The selected collection details also show whether the flag applies. Removing incremental updates from an Incremental only (4) collection with query rules changes it to Manual and adds this flag.
- **No deployments** -- 0 rows in `v_DeploymentSummary`
- **Not used as limiting collection or by include/exclude membership rules** -- no other collection uses it as its limiting collection or references it in an include/exclude membership rule
- **Not assigned to administrative users** -- the administrative user assignments read by this tool do not include this collection
- **Cleanup candidate** -- The collection is not built-in, has 0 members, has 0 deployments, and is not used as a limiting collection or in an include/exclude membership rule by another collection, and all required values are known. Administrative user assignments are not considered. If deployments or include/exclude membership rules could not be read, or another collection has an unknown limiting collection, affected flags show **Unknown**.
- **Maintenance windows** -- one or more maintenance windows are defined on the collection

The banner above the grid shows the total number of incrementally updated collections against Microsoft's recommendation of **200** maximum ([Collections best practices](https://learn.microsoft.com/en-us/intune/configmgr/core/clients/manage/collections/best-practices-for-collections)) and highlights the banner if the site exceeds 200.

## What it changes (provider cmdlets only)

This tool **never writes to the SQL database**. Per Microsoft's [support policy for manual database changes](https://learn.microsoft.com/en-us/troubleshoot/mem/configmgr/setup-migrate-backup-recovery/support-policy-for-manual-database-changes), manual changes to the Configuration Manager database are not supported, and raw SQL deletes bypass SMS Provider cleanup.

All changes run in the background worker against the `"$($SiteCode):\"` drive using only Configuration Manager cmdlets verified on Microsoft Learn:

1. **Remove collection from administrative users** (checked by default): calls `Remove-CMCollectionFromAdministrativeUser -CollectionId <ID> -UserName <LogonName> -Force` (or `-UserId <AdminID>` when no logon name is present) for each unique admin scoped to a collection being deleted.
2. **Delete collections**: calls `Remove-CMCollection -Id <ID> -Force` one collection at a time, per Microsoft Learn guidance ([How to Delete a Collection](https://learn.microsoft.com/en-us/intune/configmgr/develop/core/clients/collections/how-to-delete-a-collection)). Deleting a collection in ConfigMgr also removes deployments targeted to that collection; those deployments are listed in the Delete Plan, the confirmation dialog, and the log.

### Remove from include/exclude membership rules of referencing collections

Off by default. When checked, an outside collection that refers to a collection being deleted in an include membership rule or exclude membership rule no longer blocks that deletion. The rule is removed from the outside collection, and the outside collection is kept. Microsoft Learn: "Use this cmdlet to remove an include membership rule from a device or user collection." "Use this cmdlet to remove an exclude membership rule from a device or user collection."

- Device collections: `Remove-CMDeviceCollectionIncludeMembershipRule` and `Remove-CMDeviceCollectionExcludeMembershipRule`.
- User collections: `Remove-CMUserCollectionIncludeMembershipRule` and `Remove-CMUserCollectionExcludeMembershipRule`.
- An outside collection that uses the collection as its limiting collection still blocks deletion, unless **Also delete collections that use these as limiting collection or reference them in include/exclude membership rules** is checked. When both options are checked, that option adds only collections that use a target as their limiting collection.
- Outside built-in collections, and outside collections whose collection type is unknown, still block deletion.
- Removing an exclude membership rule is listed as a warning, naming the outside collection, when the collection being deleted has members or its member count is unknown. Microsoft Learn: "When you remove an exclude membership rule from a collection, resources may become members of the collection. This action can cause any software or configuration deployment to apply to resources in the previously excluded collection." Exclude membership rules for collections with 0 members, and all include membership rules, are listed as rule removals without a warning.
- Order: remove membership rules, remove collections from administrative users, delete collections. If a membership rule cannot be removed, the collection is blocked and is not deleted.
- WhatIf mode logs each membership rule that would be removed. The Delete Plan grid and its CSV export list the rules in **Membership Rules to Remove** / `MembershipRulesToRemove`.

### Safety rules and deletion order

- **WhatIf mode is on by default.** **WhatIf for all actions (no changes made)** in the **Actions** section applies to Delete, **Remove incremental updates**, and **Remove scheduled updates**. Uncheck it only after reviewing the **Delete Plan / Results** tab or the preview for the update action.
- **Built-in collections are always refused.** `v_Collections.IsBuiltIn` is the primary check; IDs starting with `SMS` remain protected as well.
- **Maintenance windows produce a warning, not a blocker.** The delete plan, confirmation dialog, log, and plan CSV show maintenance windows defined on the collection.
- **Missing include/exclude membership rule data blocks deletion.** If neither membership rule source can be read, the plan blocks deletion. If admin scope assignments cannot be read, deletion is blocked while **Remove collection from administrative users** is checked.
- **Collections referenced by other collections outside the plan are blocked.** This applies when another collection uses the selected collection as its limiting collection or references it in an include/exclude membership rule. Check **Also delete collections that use these as limiting collection or reference them in include/exclude membership rules** to add those non-built-in collections transitively; they are labeled `Auto-added referencing collection`.
- **Deletion order and retry rounds**: deletable collections are ordered topologically so a collection is deleted before the collections it references through its limiting collection or include/exclude membership rules. Any collection that fails is retried in up to 3 rounds, stopping early if a round makes no progress.
- **Confirmation dialog**: before running, a confirmation dialog summarizes the exact counts of collections to delete, auto-added referencing collections, blocked/skipped items, admin scope assignments to strip, targeted deployments, and maintenance windows that will be removed.

## Collection type filters

**Device collections** and **User collections** are both checked by default. The grid shows the checked collection types. If both are unchecked, the grid shows no collections. Collections whose type is unknown are not shown.

## Remove incremental updates

**Remove incremental updates** in the **Actions** section opens a preview of the checked collections showing each collection, its current refresh type, and its resulting refresh type.

| Current refresh type | Resulting refresh type |
|---|---|
| 6: Incremental updates and scheduled updates | 2: Periodic (Scheduled updates), keeping the existing schedule |
| 4: Incremental updates only | 1: Manual, no schedule |

User collections, built-in collections, and collections without incremental updates are skipped and listed in the log.

The change uses [Set-CMCollection](https://learn.microsoft.com/en-us/powershell/module/configurationmanager/set-cmcollection) with `-CollectionId` and `-RefreshType Periodic` or `Manual`. For a collection changing to Periodic, the existing `RefreshSchedule` is read before the change and checked afterward. WhatIf mode logs the changes without making them. Errors are caught per collection, and the log ends with a summary. Successfully changed rows are updated in the grid.

## Remove scheduled updates

**Remove scheduled updates** in the **Actions** section opens a preview of the checked collections flagged **Scheduled full update without query or include/exclude rules**, showing each collection, its current refresh type, and its resulting refresh type.

| Current refresh type | Resulting refresh type |
|---|---|
| 2: Periodic | 1: Manual, no schedule |
| 6: Periodic + Incremental | 4: Incremental only, keeping incremental updates |

All other checked collections are skipped and listed in the log, including built-in collections.

Before changing a collection, the tool reads it with `Get-CMCollection -Id`, loads its lazy properties, and checks its refresh type and its current [query](https://learn.microsoft.com/en-us/powershell/module/configurationmanager/get-cmcollectionquerymembershiprule), [include](https://learn.microsoft.com/en-us/powershell/module/configurationmanager/get-cmcollectionincludemembershiprule), and [exclude](https://learn.microsoft.com/en-us/powershell/module/configurationmanager/get-cmcollectionexcludemembershiprule) membership rules. A collection that now has any of those rules is skipped.

The change uses [Set-CMCollection](https://learn.microsoft.com/en-us/powershell/module/configurationmanager/set-cmcollection) with `-CollectionId` and `-RefreshType Manual` or `Continuous`. [Microsoft Learn](https://learn.microsoft.com/en-us/intune/configmgr/core/clients/manage/collections/create-collections) states that when **Schedule a full update on this collection** is disabled, the site clears the schedule. The tool reads each collection back to confirm the refresh type and that `RefreshSchedule` is empty. `Set-CMCollection -RefreshSchedule` sets a schedule and does not document how to clear one. If the stored schedule remains, the tool clears the read/write `RefreshSchedule` property of [SMS_Collection](https://learn.microsoft.com/en-us/intune/configmgr/develop/reference/core/clients/collections/sms_collection-server-wmi-class) through the [SMS Provider](https://learn.microsoft.com/en-us/intune/configmgr/develop/core/understand/how-to-modify-a-configuration-manager-object-by-using-managed-code) and reads the collection again.

WhatIf mode logs the changes without making them. Errors are caught per collection, and the log ends with a summary. Rows whose new refresh type was confirmed are updated in the grid.

## Export

- **Export Audit CSV** writes the currently filtered audit grid to UTF-8 CSV.
- **Export Plan / Results CSV** writes the current delete plan or execution results to UTF-8 CSV, including `MembershipRulesToRemove`.

## Tooltip sources

| Tooltip | Microsoft Learn source |
|---|---|
| Load Audit | [Collection views](https://learn.microsoft.com/en-us/intune/configmgr/develop/core/understand/sqlviews/collection-views-configuration-manager) |
| Cancel | None |
| Device collections; User collections; GridAudit: Collection Type | [SMS_Collection server WMI class](https://learn.microsoft.com/en-us/intune/configmgr/develop/reference/core/clients/collections/sms_collection-server-wmi-class)<br>[How to create collections](https://learn.microsoft.com/en-us/intune/configmgr/core/clients/manage/collections/create-collections) |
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
| Remove from include/exclude membership rules of referencing collections; GridPlan: Membership Rules to Remove | [Remove-CMDeviceCollectionIncludeMembershipRule](https://learn.microsoft.com/en-us/powershell/module/configurationmanager/remove-cmdevicecollectionincludemembershiprule)<br>[Remove-CMDeviceCollectionExcludeMembershipRule](https://learn.microsoft.com/en-us/powershell/module/configurationmanager/remove-cmdevicecollectionexcludemembershiprule)<br>[Remove-CMUserCollectionIncludeMembershipRule](https://learn.microsoft.com/en-us/powershell/module/configurationmanager/remove-cmusercollectionincludemembershiprule)<br>[Remove-CMUserCollectionExcludeMembershipRule](https://learn.microsoft.com/en-us/powershell/module/configurationmanager/remove-cmusercollectionexcludemembershiprule) |
| Remove incremental updates | [How to create collections](https://learn.microsoft.com/en-us/intune/configmgr/core/clients/manage/collections/create-collections)<br>[Set-CMCollection](https://learn.microsoft.com/en-us/powershell/module/configurationmanager/set-cmcollection) |
| Scheduled full update without query or include/exclude rules; Flag: Scheduled full update without query or include/exclude rules; selected collection details | [How to create collections](https://learn.microsoft.com/en-us/intune/configmgr/core/clients/manage/collections/create-collections) |
| Query rules without incremental or scheduled updates; Flag: Query rules without incremental or scheduled updates; selected collection details | [How to create collections](https://learn.microsoft.com/en-us/intune/configmgr/core/clients/manage/collections/create-collections)<br>[Set-CMCollection](https://learn.microsoft.com/en-us/powershell/module/configurationmanager/set-cmcollection) |
| Remove scheduled updates | [How to create collections](https://learn.microsoft.com/en-us/intune/configmgr/core/clients/manage/collections/create-collections)<br>[Set-CMCollection](https://learn.microsoft.com/en-us/powershell/module/configurationmanager/set-cmcollection) |
| WhatIf for all actions (no changes made) | [About common parameters](https://learn.microsoft.com/en-us/powershell/module/microsoft.powershell.core/about/about_commonparameters#-whatif) |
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

All SQL objects were present on a production Configuration Manager current branch site (Dec 2026); see [SQL sources](#sql-sources). Non-UI logic (audit flagging, deletion order, retry rounds, refusal rules, plan building, CSV export, adaptive SQL columns, SQL fallback handling, provider discovery, and XAML parsing) was tested with mocks on Linux.
