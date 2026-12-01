# New-TeamsChatRoom

WinForms tool that creates Microsoft Teams chat rooms from a custom JSON user list. Choose an empty private Team (you only) or a named group chat that invites the users you check in the picker.

**Primary path:** Microsoft Graph — [`New-MgTeam`](https://learn.microsoft.com/powershell/module/microsoft.graph.teams/new-mgteam) / [`New-MgChat`](https://learn.microsoft.com/powershell/module/microsoft.graph.teams/new-mgchat).  
**Fallback:** [`MicrosoftTeams`](https://learn.microsoft.com/microsoftteams/teams-powershell-overview) module — `New-Team` / `Add-TeamUser` (invite mode becomes a private Team with members, because that module has no group-chat cmdlet).

On **Connect**, the script installs any missing modules from the PowerShell Gallery into `CurrentUser` (unless you pass `-SkipModuleInstall`), then signs in to Graph and/or MicrosoftTeams.

## Requirements

| Requirement | Details |
|---|---|
| OS / shell | Windows. Windows PowerShell 5.1 or PowerShell 7+, started in STA (`powershell.exe -STA` / default for `powershell.exe -File`). |
| Network | First run may download `Microsoft.Graph.Authentication`, `Microsoft.Graph.Teams`, and `MicrosoftTeams` from PSGallery. |
| Modules | Auto-installed when missing. Use `-SkipModuleInstall` if your machine is locked down and modules are pre-provisioned. |
| Graph delegated scopes | `User.Read`, `Chat.Create`, `Team.Create` only. These do **not** require admin consent by default; your tenant’s user-consent policy can still block them. |
| MicrosoftTeams auth | Separate `Connect-MicrosoftTeams` login when Graph is down or a Graph create fails. |
| Entra / Teams rights | Signed-in account must be allowed to create chats/Teams in the tenant (some orgs disable Team creation for standard users). |
| RSAT Active Directory (optional) | `ActiveDirectory` module. When present, missing `displayName` / `upn` values are filled from `Get-ADUser`. Use `-SkipAdEnrichment` to turn this off. |

### Does Graph need more than a standard user?

For this tool’s delegated scopes: **usually no admin role and no admin consent**.

| Scope | Typical admin consent? | Notes |
|---|---|---|
| `User.Read` | No | Read signed-in profile. |
| `Chat.Create` | No | Create group chats as the signed-in user. |
| `Team.Create` | No | Create Teams as the signed-in user, if the tenant allows users to create Teams. |

Heavier scopes such as `Chat.ReadWrite` and `TeamMember.ReadWrite.All` were intentionally **not** requested (they are more likely to hit consent policy / admin approval). Members are added in the create payload (Graph) or via `Add-TeamUser` (fallback).

Still required in practice:

1. Work or school account with Teams.
2. Tenant allows the operation (user-created Teams, chat, inviting the selected people).
3. User consent enabled for these Graph permissions, **or** an admin has already consented the Microsoft Graph PowerShell / MicrosoftTeams apps for the org.

## Usage

```powershell
# From this folder — installs missing modules on Connect if needed
powershell.exe -NoProfile -STA -File .\New-TeamsChatRoom.ps1

# Point at your user list
powershell.exe -NoProfile -STA -File .\New-TeamsChatRoom.ps1 -UsersJsonPath .\users.json

# Do not call AD; do not auto-install modules
powershell.exe -NoProfile -STA -File .\New-TeamsChatRoom.ps1 -UsersJsonPath .\users.json -SkipAdEnrichment -SkipModuleInstall
```

1. **Connect** installs missing modules (unless skipped), then signs in to Graph and MicrosoftTeams (either or both).
2. **Browse...** loads a users JSON file into the picker (or place `users.json` next to the script; it loads automatically).
3. Enter a **Room name / topic**.
4. Choose **Empty room** or **Invite selected users**, check people if inviting, then **Create room**.

## Users JSON

Copy `users.sample.json` to `users.json` and replace the placeholder GUIDs with real Entra object IDs.

Top-level array:

```json
[
  {
    "id": "11111111-1111-1111-1111-111111111111",
    "displayName": "Alex Wilber",
    "upn": "alexw@contoso.com",
    "mail": "alexw@contoso.com",
    "samAccountName": "alexw",
    "role": "owner"
  }
]
```

Or wrap the list:

```json
{
  "users": [
    { "id": "11111111-1111-1111-1111-111111111111", "displayName": "Alex Wilber" }
  ]
}
```

| Field | Required | Notes |
|---|---|---|
| `id` | Yes | Entra user object ID (GUID). Also accepted as `objectId` / `userId`. |
| `displayName` | No | Shown in the picker. Falls back to UPN, then id. |
| `upn` | Strongly recommended | Required for MicrosoftTeams fallback when Graph cannot resolve the user. |
| `mail` | No | Used as UPN fallback for Teams module adds. |
| `samAccountName` | No | Used for optional AD enrichment. |
| `role` | No | Graph chat: `owner` (default) or `guest`. Teams fallback: `owner` → Owner, otherwise Member. |

## Behavior

- **Empty room** — private Team, signed-in user as owner, no other members. Graph first (`New-MgTeam`); on failure, `New-Team`.
- **Invite selected users** — Graph group chat with topic (`New-MgChat`). If that fails or Graph is offline, fallback creates a **private Team** and `Add-TeamUser` for each selected person (needs UPN).
- Filter box narrows the list; **Select visible** / **Clear selection** change the checked set.
- Status lines go to the log panel at the bottom.

## File structure

```
Teams/New-TeamsChatRoom/
    New-TeamsChatRoom.ps1     # WinForms tool
    users.sample.json        # Example picker payload
    README.md                # This file
```

## References

- [Create chat](https://learn.microsoft.com/graph/api/chat-post)
- [Create team](https://learn.microsoft.com/graph/api/team-post)
- [New-MgChat](https://learn.microsoft.com/powershell/module/microsoft.graph.teams/new-mgchat)
- [New-MgTeam](https://learn.microsoft.com/powershell/module/microsoft.graph.teams/new-mgteam)
- [New-Team](https://learn.microsoft.com/powershell/module/microsoftteams/new-team)
- [Add-TeamUser](https://learn.microsoft.com/powershell/module/microsoftteams/add-teamuser)
