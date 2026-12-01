# New-TeamsChatRoom

WinForms tool that creates Microsoft Teams chat rooms from a custom JSON user list. Choose an empty private Team (you only) or a named group chat that invites the users you check in the picker.

Empty rooms use [`New-MgTeam`](https://learn.microsoft.com/powershell/module/microsoft.graph.teams/new-mgteam) (private Team, owner only). Invited rooms use [`New-MgChat`](https://learn.microsoft.com/powershell/module/microsoft.graph.teams/new-mgchat) (`chatType = group`). Group chats need you plus at least one other member; that is why “empty” is modeled as a private Team.

## Requirements

| Requirement | Details |
|---|---|
| OS / shell | Windows. Windows PowerShell 5.1 or PowerShell 7+, started in STA (`powershell.exe -STA` / default for `powershell.exe -File`). |
| Microsoft Graph PowerShell | `Microsoft.Graph.Authentication`, `Microsoft.Graph.Teams` (install with `Install-Module Microsoft.Graph -Scope CurrentUser`). |
| Graph permissions (delegated) | `User.Read`, `Chat.Create`, `Chat.ReadWrite`, `Team.Create`, `TeamMember.ReadWrite.All`. Consent when `Connect-MgGraph` opens the browser/device login. |
| Entra / Teams rights | Signed-in account must be allowed to create Teams and group chats in your tenant. |
| RSAT Active Directory (optional) | `ActiveDirectory` module. When present, missing `displayName` / `upn` values are filled from `Get-ADUser` by `samAccountName`, object GUID, or UPN. Use `-SkipAdEnrichment` to turn this off. |

## Usage

```powershell
# From this folder
powershell.exe -NoProfile -STA -File .\New-TeamsChatRoom.ps1

# Point at your user list
powershell.exe -NoProfile -STA -File .\New-TeamsChatRoom.ps1 -UsersJsonPath .\users.json

# Do not call AD
powershell.exe -NoProfile -STA -File .\New-TeamsChatRoom.ps1 -UsersJsonPath .\users.json -SkipAdEnrichment
```

1. **Connect** signs in to Microsoft Graph and requests the scopes above.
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
| `upn` | No | `userPrincipalName`. |
| `mail` | No | Secondary label only. |
| `samAccountName` | No | Used for optional AD enrichment. |
| `role` | No | Chat member role: `owner` (default) or `guest`. |

## Behavior

- **Empty room** — private Team from the standard template, `General` channel, signed-in user as owner, no other members. Provisioning can take a short time before the Team appears in the client.
- **Invite selected users** — group chat with the given topic; membership is you plus every checked user (duplicates of you are skipped). Needs at least one invitee.
- Filter box narrows the list; **Select visible** / **Clear selection** only change the checked set.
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
- [Add member to a chat](https://learn.microsoft.com/graph/api/chat-post-members)
- [New-MgChat](https://learn.microsoft.com/powershell/module/microsoft.graph.teams/new-mgchat)
- [New-MgTeam](https://learn.microsoft.com/powershell/module/microsoft.graph.teams/new-mgteam)
