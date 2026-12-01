#requires -Version 5.1
<#
.SYNOPSIS
    WinForms GUI for creating Microsoft Teams chat rooms from a JSON user list.

.DESCRIPTION
    Loads Entra ID / Microsoft 365 user object IDs from a custom JSON file into a
    searchable multi-select picker. Creates either:
      - an empty private Team (owner only), or
      - a named group chat that invites the selected users automatically.

    Prefers Microsoft Graph (New-MgTeam / New-MgChat). If Graph is unavailable or a
    create call fails, falls back to the MicrosoftTeams module (New-Team /
    Add-TeamUser). Missing modules are installed from PSGallery for CurrentUser
    unless -SkipModuleInstall is set. Optionally enriches display names from
    on-premises Active Directory when the RSAT ActiveDirectory module is present.

.PARAMETER UsersJsonPath
    Path to the JSON file that seeds the user picker. Defaults to users.json beside
    this script when that file exists.

.PARAMETER SkipAdEnrichment
    Do not call Get-ADUser to fill missing display names / UPNs.

.PARAMETER SkipModuleInstall
    Do not auto-install Microsoft.Graph.* or MicrosoftTeams from the PowerShell Gallery.

.EXAMPLE
    powershell.exe -NoProfile -STA -File .\New-TeamsChatRoom.ps1

.EXAMPLE
    powershell.exe -NoProfile -STA -File .\New-TeamsChatRoom.ps1 -UsersJsonPath .\users.json
#>
[CmdletBinding()]
param(
    [string]$UsersJsonPath,

    [switch]$SkipAdEnrichment,

    [switch]$SkipModuleInstall
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if ([System.Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') {
    throw "WinForms requires a single-threaded apartment. Start with: powershell.exe -STA -File `"$PSCommandPath`""
}

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

$script:AppTitle = 'New Teams Chat Room'
# Delegated scopes that normally do not require admin consent (tenant policy still applies).
$script:GraphScopes = @(
    'User.Read',
    'Chat.Create',
    'Team.Create'
)
$script:AllUsers = [System.Collections.Generic.List[object]]::new()
$script:CheckedIds = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
$script:CurrentUserId = $null
$script:CurrentUserUpn = $null
$script:IsConnected = $false
$script:GraphReady = $false
$script:TeamsModuleReady = $false
$script:ListIndexToId = @{}
$script:txtLog = $null
$script:txtFilter = $null
$script:lstUsers = $null
$script:lblCount = $null
$script:lblSelected = $null
$script:lblConn = $null
$script:lblPickerHint = $null
$script:btnConnect = $null
$script:btnCreate = $null
$script:btnSelectAll = $null
$script:btnClearSel = $null
$script:rbEmpty = $null
$script:rbInvite = $null
$script:txtTopic = $null
$script:txtDescription = $null
$script:txtUsersPath = $null

#region Helpers

function Write-UiLog {
    param(
        [Parameter(Mandatory)]
        [string]$Message,

        [ValidateSet('Info', 'Success', 'Warn', 'Error')]
        [string]$Level = 'Info'
    )

    $stamp = Get-Date -Format 'HH:mm:ss'
    $prefix = switch ($Level) {
        'Success' { 'OK' }
        'Warn'    { 'WARN' }
        'Error'   { 'ERROR' }
        default   { 'INFO' }
    }
    $line = '[{0}] {1}: {2}' -f $stamp, $prefix, $Message
    if ($null -ne $script:txtLog -and -not $script:txtLog.IsDisposed) {
        $script:txtLog.AppendText($line + [Environment]::NewLine)
        $script:txtLog.SelectionStart = $script:txtLog.TextLength
        $script:txtLog.ScrollToCaret()
    }
    else {
        Write-Host $line
    }
}

function Show-UiMessage {
    param(
        [Parameter(Mandatory)]
        [string]$Text,

        [System.Windows.Forms.MessageBoxIcon]$Icon = [System.Windows.Forms.MessageBoxIcon]::Information
    )

    [System.Windows.Forms.MessageBox]::Show(
        $Text,
        $script:AppTitle,
        [System.Windows.Forms.MessageBoxButtons]::OK,
        $Icon
    ) | Out-Null
}

function Test-GuidString {
    param([string]$Value)
    if ([string]::IsNullOrWhiteSpace($Value)) { return $false }
    $guid = [guid]::Empty
    return [guid]::TryParse($Value, [ref]$guid)
}

function Get-UserBindUri {
    param([Parameter(Mandatory)][string]$UserId)
    return "https://graph.microsoft.com/v1.0/users('$UserId')"
}

function New-ConversationMember {
    param(
        [Parameter(Mandatory)][string]$UserId,
        [string[]]$Roles = @('owner')
    )

    return @{
        '@odata.type'      = '#microsoft.graph.aadUserConversationMember'
        roles              = @($Roles)
        'user@odata.bind'  = (Get-UserBindUri -UserId $UserId)
    }
}

function Test-ModuleInstalled {
    param([Parameter(Mandatory)][string]$Name)
    return [bool](Get-Module -ListAvailable -Name $Name | Select-Object -First 1)
}

function Install-GalleryModule {
    param(
        [Parameter(Mandatory)][string]$Name
    )

    if (Test-ModuleInstalled -Name $Name) {
        return
    }

    if ($SkipModuleInstall) {
        throw "Required module '$Name' is not installed. Install it or omit -SkipModuleInstall."
    }

    Write-UiLog "Installing module '$Name' from PSGallery (CurrentUser)..."

    if (-not (Get-PackageProvider -Name NuGet -ListAvailable -ErrorAction SilentlyContinue)) {
        Write-UiLog 'Installing NuGet package provider...'
        Install-PackageProvider -Name NuGet -MinimumVersion 2.8.5.201 -Force -Scope CurrentUser -ErrorAction Stop | Out-Null
    }

    $repo = Get-PSRepository -Name PSGallery -ErrorAction SilentlyContinue
    if ($null -eq $repo) {
        throw 'PSGallery repository is not registered. Register it, then retry.'
    }

    Install-Module -Name $Name -Scope CurrentUser -Force -AllowClobber -Confirm:$false -ErrorAction Stop
    if (-not (Test-ModuleInstalled -Name $Name)) {
        throw "Install-Module reported success but '$Name' is still not available."
    }

    Write-UiLog ("Installed '{0}'." -f $Name) -Level Success
}

function Initialize-TeamsChatRoomModules {
    $graphModules = @(
        'Microsoft.Graph.Authentication',
        'Microsoft.Graph.Teams'
    )

    foreach ($name in $graphModules) {
        try {
            Install-GalleryModule -Name $name
            Import-Module $name -ErrorAction Stop
        }
        catch {
            Write-UiLog ("Graph module '{0}' unavailable: {1}" -f $name, $_.Exception.Message) -Level Warn
        }
    }

    try {
        Install-GalleryModule -Name 'MicrosoftTeams'
        Import-Module MicrosoftTeams -ErrorAction Stop
    }
    catch {
        Write-UiLog ("MicrosoftTeams module unavailable: {0}" -f $_.Exception.Message) -Level Warn
    }

    $graphOk = (Test-ModuleInstalled -Name 'Microsoft.Graph.Authentication') -and (Test-ModuleInstalled -Name 'Microsoft.Graph.Teams')
    $teamsOk = Test-ModuleInstalled -Name 'MicrosoftTeams'
    if (-not $graphOk -and -not $teamsOk) {
        throw 'Neither Microsoft Graph Teams modules nor MicrosoftTeams could be installed/imported.'
    }
}

function Connect-TeamsChatRoomGraph {
    $script:GraphReady = $false

    if (-not (Get-Command Connect-MgGraph -ErrorAction SilentlyContinue)) {
        throw 'Connect-MgGraph is not available.'
    }

    $context = Get-MgContext -ErrorAction SilentlyContinue
    $missingScopes = @()
    if ($null -eq $context) {
        $missingScopes = $script:GraphScopes
    }
    else {
        $granted = @($context.Scopes)
        foreach ($scope in $script:GraphScopes) {
            if ($granted -notcontains $scope) {
                $missingScopes += $scope
            }
        }
    }

    if ($missingScopes.Count -gt 0 -or $null -eq $context) {
        Write-UiLog "Connecting to Microsoft Graph (scopes: $($script:GraphScopes -join ', '))..."
        Connect-MgGraph -Scopes $script:GraphScopes -ErrorAction Stop | Out-Null
        $context = Get-MgContext
    }

    if ($null -eq $context) {
        throw 'Microsoft Graph connection failed.'
    }

    $me = Invoke-MgGraphRequest -Method GET -Uri 'https://graph.microsoft.com/v1.0/me?$select=id,displayName,userPrincipalName' -ErrorAction Stop
    if ($me -is [hashtable]) {
        $me = [pscustomobject]$me
    }

    $meId = [string]$me.id
    $meUpn = [string]$me.userPrincipalName
    $meName = [string]$me.displayName
    if (-not $meId) {
        throw 'Could not resolve the signed-in user id from Microsoft Graph /me.'
    }

    $script:CurrentUserId = $meId
    $script:CurrentUserUpn = $meUpn
    $script:GraphReady = $true

    Write-UiLog ("Graph signed in as {0} ({1})" -f $meName, $meUpn) -Level Success
    return $me
}

function Connect-TeamsChatRoomTeamsModule {
    $script:TeamsModuleReady = $false

    if (-not (Get-Command Connect-MicrosoftTeams -ErrorAction SilentlyContinue)) {
        throw 'Connect-MicrosoftTeams is not available.'
    }

    Write-UiLog 'Connecting with MicrosoftTeams module...'
    Connect-MicrosoftTeams -ErrorAction Stop | Out-Null
    $script:TeamsModuleReady = $true

    if (-not $script:CurrentUserUpn) {
        try {
            $tenant = Get-CsTenant -ErrorAction SilentlyContinue
            if ($null -ne $tenant -and $null -ne $tenant.PSObject.Properties['DisplayName']) {
                Write-UiLog ("MicrosoftTeams connected (tenant: {0})." -f $tenant.DisplayName) -Level Success
            }
            else {
                Write-UiLog 'MicrosoftTeams connected.' -Level Success
            }
        }
        catch {
            Write-UiLog 'MicrosoftTeams connected.' -Level Success
        }
    }
    else {
        Write-UiLog ("MicrosoftTeams connected (account context: {0})." -f $script:CurrentUserUpn) -Level Success
    }
}

function Connect-TeamsChatRoomSession {
    Initialize-TeamsChatRoomModules

    $script:GraphReady = $false
    $script:TeamsModuleReady = $false
    $errors = [System.Collections.Generic.List[string]]::new()

    try {
        Connect-TeamsChatRoomGraph | Out-Null
    }
    catch {
        $errors.Add("Graph: $($_.Exception.Message)")
        Write-UiLog ("Graph connect failed: {0}" -f $_.Exception.Message) -Level Warn
    }

    try {
        Connect-TeamsChatRoomTeamsModule
    }
    catch {
        $errors.Add("MicrosoftTeams: $($_.Exception.Message)")
        Write-UiLog ("MicrosoftTeams connect failed: {0}" -f $_.Exception.Message) -Level Warn
    }

    if (-not $script:GraphReady -and -not $script:TeamsModuleReady) {
        throw ("Could not connect with Graph or MicrosoftTeams.`r`n{0}" -f ($errors -join "`r`n"))
    }

    $script:IsConnected = $true
}

function ConvertTo-PickerUser {
    param([Parameter(Mandatory)]$InputObject)

    $id = $null
    foreach ($prop in @('id', 'Id', 'objectId', 'ObjectId', 'userId', 'UserId')) {
        if ($null -ne $InputObject.PSObject.Properties[$prop] -and $InputObject.$prop) {
            $id = [string]$InputObject.$prop
            break
        }
    }

    if (-not (Test-GuidString -Value $id)) {
        throw "Each JSON user requires a GUID 'id' (Entra object ID). Bad entry: $($InputObject | ConvertTo-Json -Compress)"
    }

    $displayName = $null
    foreach ($prop in @('displayName', 'DisplayName', 'name', 'Name')) {
        if ($null -ne $InputObject.PSObject.Properties[$prop] -and $InputObject.$prop) {
            $displayName = [string]$InputObject.$prop
            break
        }
    }

    $upn = $null
    foreach ($prop in @('upn', 'UPN', 'userPrincipalName', 'UserPrincipalName')) {
        if ($null -ne $InputObject.PSObject.Properties[$prop] -and $InputObject.$prop) {
            $upn = [string]$InputObject.$prop
            break
        }
    }

    $mail = $null
    foreach ($prop in @('mail', 'Mail', 'email', 'Email')) {
        if ($null -ne $InputObject.PSObject.Properties[$prop] -and $InputObject.$prop) {
            $mail = [string]$InputObject.$prop
            break
        }
    }

    $sam = $null
    foreach ($prop in @('samAccountName', 'SamAccountName', 'sAMAccountName')) {
        if ($null -ne $InputObject.PSObject.Properties[$prop] -and $InputObject.$prop) {
            $sam = [string]$InputObject.$prop
            break
        }
    }

    $role = 'owner'
    if ($null -ne $InputObject.PSObject.Properties['role'] -and $InputObject.role) {
        $role = [string]$InputObject.role
    }
    elseif ($null -ne $InputObject.PSObject.Properties['Role'] -and $InputObject.Role) {
        $role = [string]$InputObject.Role
    }

    if ($role -notin @('owner', 'guest', 'member')) {
        $role = 'owner'
    }

    return [pscustomobject]@{
        Id           = $id.Trim()
        DisplayName  = if ($displayName) { $displayName.Trim() } else { $null }
        Upn          = if ($upn) { $upn.Trim() } else { $null }
        Mail         = if ($mail) { $mail.Trim() } else { $null }
        SamAccountName = if ($sam) { $sam.Trim() } else { $null }
        Role         = $role.ToLowerInvariant()
    }
}

function Update-UserFromActiveDirectory {
    param([Parameter(Mandatory)]$User)

    if (-not (Get-Module -ListAvailable -Name ActiveDirectory)) {
        return $User
    }

    Import-Module ActiveDirectory -ErrorAction Stop

    $adUser = $null
    if ($User.SamAccountName) {
        $adUser = Get-ADUser -Identity $User.SamAccountName -Properties DisplayName, UserPrincipalName, Mail -ErrorAction SilentlyContinue
    }
    if ($null -eq $adUser) {
        $adUser = Get-ADUser -Identity $User.Id -Properties DisplayName, UserPrincipalName, Mail -ErrorAction SilentlyContinue
    }
    if ($null -eq $adUser -and $User.Upn) {
        $adUser = Get-ADUser -Filter "UserPrincipalName -eq '$($User.Upn.Replace("'","''"))'" -Properties DisplayName, UserPrincipalName, Mail -ErrorAction SilentlyContinue
    }

    if ($null -eq $adUser) {
        return $User
    }

    if (-not $User.DisplayName -and $adUser.DisplayName) { $User.DisplayName = $adUser.DisplayName }
    if (-not $User.Upn -and $adUser.UserPrincipalName) { $User.Upn = $adUser.UserPrincipalName }
    if (-not $User.Mail -and $adUser.Mail) { $User.Mail = $adUser.Mail }
    if (-not $User.SamAccountName -and $adUser.SamAccountName) { $User.SamAccountName = $adUser.SamAccountName }
    return $User
}

function Import-UsersJsonFile {
    param(
        [Parameter(Mandatory)][string]$Path,
        [switch]$SkipAdEnrichment
    )

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "Users JSON not found: $Path"
    }

    $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
    if ([string]::IsNullOrWhiteSpace($raw)) {
        throw "Users JSON is empty: $Path"
    }

    $parsed = $raw | ConvertFrom-Json
    $items = @()
    if ($parsed -is [System.Array]) {
        $items = @($parsed)
    }
    elseif ($null -ne $parsed.PSObject.Properties['users']) {
        $items = @($parsed.users)
    }
    elseif ($null -ne $parsed.PSObject.Properties['Users']) {
        $items = @($parsed.Users)
    }
    else {
        $items = @($parsed)
    }

    if ($items.Count -eq 0) {
        throw "No users found in JSON: $Path"
    }

    $useAd = -not $SkipAdEnrichment.IsPresent -and (Get-Module -ListAvailable -Name ActiveDirectory)
    if ($useAd) {
        Write-UiLog 'RSAT ActiveDirectory module detected; enriching missing names when possible.'
    }

    $list = [System.Collections.Generic.List[object]]::new()
    foreach ($item in $items) {
        $user = ConvertTo-PickerUser -InputObject $item
        if ($useAd -and (-not $user.DisplayName -or -not $user.Upn)) {
            try {
                $user = Update-UserFromActiveDirectory -User $user
            }
            catch {
                Write-UiLog ("AD lookup failed for {0}: {1}" -f $user.Id, $_.Exception.Message) -Level Warn
            }
        }
        if (-not $user.DisplayName) {
            $user.DisplayName = if ($user.Upn) { $user.Upn } else { $user.Id }
        }
        $list.Add($user)
    }

    return $list
}

function Get-UserLabel {
    param([Parameter(Mandatory)]$User)
    $secondary = if ($User.Upn) { $User.Upn } elseif ($User.Mail) { $User.Mail } else { $User.Id }
    return '{0}  <{1}>' -f $User.DisplayName, $secondary
}

function Resolve-InviteeUpn {
    param([Parameter(Mandatory)]$User)

    if ($User.Upn) { return $User.Upn }
    if ($User.Mail) { return $User.Mail }

    if ($script:GraphReady -and (Get-Command Get-MgUser -ErrorAction SilentlyContinue)) {
        try {
            $graphUser = Get-MgUser -UserId $User.Id -Property UserPrincipalName -ErrorAction Stop
            if ($graphUser.UserPrincipalName) {
                return [string]$graphUser.UserPrincipalName
            }
        }
        catch {
            Write-UiLog ("Could not resolve UPN via Graph for {0}: {1}" -f $User.Id, $_.Exception.Message) -Level Warn
        }
    }

    if ($script:GraphReady) {
        try {
            $raw = Invoke-MgGraphRequest -Method GET -Uri ("https://graph.microsoft.com/v1.0/users/{0}?`$select=userPrincipalName" -f $User.Id) -ErrorAction Stop
            if ($raw -is [hashtable]) { $raw = [pscustomobject]$raw }
            if ($raw.userPrincipalName) { return [string]$raw.userPrincipalName }
        }
        catch {
            Write-UiLog ("Could not resolve UPN via /users for {0}: {1}" -f $User.Id, $_.Exception.Message) -Level Warn
        }
    }

    throw "MicrosoftTeams fallback needs a UPN for '$($User.DisplayName)' ($($User.Id)). Add upn to the JSON or connect with Graph so it can be resolved."
}

function New-EmptyRoomViaGraph {
    param(
        [Parameter(Mandatory)][string]$Topic,
        [string]$Description
    )

    if (-not $script:CurrentUserId) {
        throw 'Graph empty-room create needs the signed-in user object id.'
    }

    $members = @(
        (New-ConversationMember -UserId $script:CurrentUserId -Roles @('owner'))
    )

    $params = @{
        'template@odata.bind' = "https://graph.microsoft.com/v1.0/teamsTemplates('standard')"
        visibility            = 'Private'
        displayName           = $Topic
        description           = $(if ($Description) { $Description } else { "Chat room created by $script:AppTitle" })
        firstChannelName      = 'General'
        members               = $members
    }

    Write-UiLog "Creating empty private Team via Graph '$Topic'..."
    $responseHeaders = $null
    $team = New-MgTeam -BodyParameter $params -ResponseHeadersVariable responseHeaders -ErrorAction Stop

    $teamId = $null
    if ($null -ne $team -and $null -ne $team.PSObject.Properties['Id'] -and $team.Id) {
        $teamId = [string]$team.Id
    }

    if (-not $teamId -and $null -ne $responseHeaders) {
        $location = $null
        foreach ($key in @('Location', 'Content-Location', 'location', 'content-location')) {
            if ($responseHeaders.ContainsKey($key) -and $responseHeaders[$key]) {
                $location = [string]$responseHeaders[$key]
                break
            }
        }
        if ($location) {
            Write-UiLog "Team accepted for provisioning: $location"
            return [pscustomobject]@{ Id = $location; DisplayName = $Topic; Provider = 'Graph' }
        }
    }

    if ($null -eq $team) {
        return [pscustomobject]@{ Id = $null; DisplayName = $Topic; Provider = 'Graph' }
    }

    return [pscustomobject]@{
        Id          = $teamId
        DisplayName = $Topic
        Provider    = 'Graph'
    }
}

function New-EmptyRoomViaTeamsModule {
    param(
        [Parameter(Mandatory)][string]$Topic,
        [string]$Description
    )

    Write-UiLog "Creating empty private Team via MicrosoftTeams '$Topic'..."
    $newTeamParams = @{
        DisplayName = $Topic
        Visibility  = 'Private'
        ErrorAction = 'Stop'
    }
    if ($Description) {
        $newTeamParams['Description'] = $Description
    }
    else {
        $newTeamParams['Description'] = "Chat room created by $script:AppTitle"
    }

    $team = New-Team @newTeamParams
    $groupId = $null
    if ($null -ne $team -and $null -ne $team.PSObject.Properties['GroupId'] -and $team.GroupId) {
        $groupId = [string]$team.GroupId
    }
    elseif ($null -ne $team -and $null -ne $team.PSObject.Properties['Id'] -and $team.Id) {
        $groupId = [string]$team.Id
    }

    return [pscustomobject]@{
        Id          = $groupId
        DisplayName = $Topic
        Provider    = 'MicrosoftTeams'
    }
}

function New-TeamsEmptyRoom {
    param(
        [Parameter(Mandatory)][string]$Topic,
        [string]$Description
    )

    if (-not $script:IsConnected) {
        throw 'Connect before creating a room.'
    }

    $graphError = $null
    if ($script:GraphReady) {
        try {
            return (New-EmptyRoomViaGraph -Topic $Topic -Description $Description)
        }
        catch {
            $graphError = $_.Exception.Message
            Write-UiLog ("Graph empty-room create failed: {0}" -f $graphError) -Level Warn
        }
    }

    if ($script:TeamsModuleReady) {
        if ($graphError) {
            Write-UiLog 'Falling back to MicrosoftTeams module for empty room...'
        }
        return (New-EmptyRoomViaTeamsModule -Topic $Topic -Description $Description)
    }

    if ($graphError) {
        throw "Empty room create failed via Graph and MicrosoftTeams is not connected. Graph error: $graphError"
    }
    throw 'No connected provider can create an empty room.'
}

function New-GroupChatViaGraph {
    param(
        [Parameter(Mandatory)][string]$Topic,
        [Parameter(Mandatory)][object[]]$Invitees
    )

    if (-not $script:CurrentUserId) {
        throw 'Graph group-chat create needs the signed-in user object id.'
    }

    $memberMap = @{}
    $memberMap[$script:CurrentUserId] = (New-ConversationMember -UserId $script:CurrentUserId -Roles @('owner'))

    foreach ($user in $Invitees) {
        if ($user.Id -eq $script:CurrentUserId) { continue }
        $roles = if ($user.Role -eq 'guest') { @('guest') } else { @('owner') }
        $memberMap[$user.Id] = (New-ConversationMember -UserId $user.Id -Roles $roles)
    }

    if ($memberMap.Count -lt 2) {
        throw 'Group chats need at least two distinct members (you plus one invitee).'
    }

    $params = @{
        chatType = 'group'
        topic    = $Topic
        members  = @($memberMap.Values)
    }

    Write-UiLog ("Creating group chat via Graph '{0}' with {1} member(s)..." -f $Topic, $memberMap.Count)
    $chat = New-MgChat -BodyParameter $params -ErrorAction Stop
    $chatId = $null
    $webUrl = $null
    if ($null -ne $chat -and $null -ne $chat.PSObject.Properties['Id']) { $chatId = [string]$chat.Id }
    if ($null -ne $chat -and $null -ne $chat.PSObject.Properties['WebUrl']) { $webUrl = [string]$chat.WebUrl }
    return [pscustomobject]@{
        Id       = $chatId
        WebUrl   = $webUrl
        Provider = 'Graph'
    }
}

function New-InvitedRoomViaTeamsModule {
    param(
        [Parameter(Mandatory)][string]$Topic,
        [string]$Description,
        [Parameter(Mandatory)][object[]]$Invitees
    )

    Write-UiLog 'MicrosoftTeams has no group-chat cmdlet; creating a private Team and adding selected users...'
    $team = New-EmptyRoomViaTeamsModule -Topic $Topic -Description $Description
    if (-not $team.Id) {
        throw 'MicrosoftTeams created a Team but returned no GroupId.'
    }

    foreach ($user in $Invitees) {
        if ($script:CurrentUserId -and $user.Id -eq $script:CurrentUserId) { continue }
        if ($script:CurrentUserUpn -and $user.Upn -and ($user.Upn -eq $script:CurrentUserUpn)) { continue }

        $upn = Resolve-InviteeUpn -User $user
        $role = if ($user.Role -eq 'owner') { 'Owner' } else { 'Member' }
        Write-UiLog ("Adding {0} as {1}..." -f $upn, $role)
        Add-TeamUser -GroupId $team.Id -User $upn -Role $role -ErrorAction Stop | Out-Null
    }

    return [pscustomobject]@{
        Id          = $team.Id
        DisplayName = $Topic
        Provider    = 'MicrosoftTeams'
        Kind        = 'TeamWithMembers'
    }
}

function New-TeamsGroupChatRoom {
    param(
        [Parameter(Mandatory)][string]$Topic,
        [string]$Description,
        [Parameter(Mandatory)][object[]]$Invitees
    )

    if (-not $script:IsConnected) {
        throw 'Connect before creating a room.'
    }

    if ($Invitees.Count -lt 1) {
        throw 'Select at least one user to invite.'
    }

    $graphError = $null
    if ($script:GraphReady) {
        try {
            return (New-GroupChatViaGraph -Topic $Topic -Invitees $Invitees)
        }
        catch {
            $graphError = $_.Exception.Message
            Write-UiLog ("Graph group-chat create failed: {0}" -f $graphError) -Level Warn
        }
    }

    if ($script:TeamsModuleReady) {
        if ($graphError) {
            Write-UiLog 'Falling back to MicrosoftTeams module (private Team + members)...'
        }
        return (New-InvitedRoomViaTeamsModule -Topic $Topic -Description $Description -Invitees $Invitees)
    }

    if ($graphError) {
        throw "Invite create failed via Graph and MicrosoftTeams is not connected. Graph error: $graphError"
    }
    throw 'No connected provider can create an invited room.'
}

#endregion Helpers

#region UI

function Update-ConnectionLabel {
    if ($script:IsConnected) {
        $parts = @()
        if ($script:GraphReady) { $parts += 'Graph' }
        if ($script:TeamsModuleReady) { $parts += 'MicrosoftTeams' }
        $who = if ($script:CurrentUserUpn) { $script:CurrentUserUpn } else { 'signed in' }
        $script:lblConn.Text = ("Connected ({0}): {1}" -f ($parts -join ' + '), $who)
        $script:lblConn.ForeColor = [System.Drawing.Color]::DarkGreen
        $script:btnConnect.Text = 'Reconnect'
    }
    else {
        $script:lblConn.Text = 'Not connected (Graph / MicrosoftTeams)'
        $script:lblConn.ForeColor = [System.Drawing.Color]::DarkRed
        $script:btnConnect.Text = 'Connect'
    }
}

function Update-ModeUi {
    $invite = $script:rbInvite.Checked
    $script:lstUsers.Enabled = $invite
    $script:txtFilter.Enabled = $invite
    $script:btnSelectAll.Enabled = $invite
    $script:btnClearSel.Enabled = $invite
    $script:lblPickerHint.Text = if ($invite) {
        'Check the users to invite into the group chat.'
    }
    else {
        'Empty room creates a private Team with only you as owner. Invite people later in Teams.'
    }
}

function Refresh-UserList {
    # $script:CheckedIds is the source of truth while rebuilding the visible list.
    $filter = ''
    if ($null -ne $script:txtFilter) {
        $filter = $script:txtFilter.Text.Trim()
    }

    $script:lstUsers.BeginUpdate()
    try {
        $script:lstUsers.Items.Clear()
        $script:ListIndexToId = @{}
        $visibleIndex = 0
        foreach ($user in $script:AllUsers) {
            if ($filter) {
                $hay = ('{0} {1} {2} {3}' -f $user.DisplayName, $user.Upn, $user.Mail, $user.Id)
                if ($hay -notlike "*$filter*") { continue }
            }

            $label = Get-UserLabel -User $user
            [void]$script:lstUsers.Items.Add($label)
            $script:ListIndexToId[$visibleIndex] = $user.Id
            if ($script:CheckedIds.Contains($user.Id)) {
                $script:lstUsers.SetItemChecked($visibleIndex, $true)
            }
            $visibleIndex++
        }
    }
    finally {
        $script:lstUsers.EndUpdate()
    }

    $script:lblCount.Text = "Loaded: $($script:AllUsers.Count)  |  Showing: $($script:lstUsers.Items.Count)"
    $script:lblSelected.Text = "Selected: $($script:CheckedIds.Count)"
}

function Sync-CheckedFromVisibleList {
    if ($null -eq $script:ListIndexToId) { return }
    for ($i = 0; $i -lt $script:lstUsers.Items.Count; $i++) {
        $id = $script:ListIndexToId[$i]
        if (-not $id) { continue }
        if ($script:lstUsers.GetItemChecked($i)) {
            [void]$script:CheckedIds.Add($id)
        }
        else {
            [void]$script:CheckedIds.Remove($id)
        }
    }
    $script:lblSelected.Text = "Selected: $($script:CheckedIds.Count)"
}

function Load-UsersIntoUi {
    param([Parameter(Mandatory)][string]$Path)

    Write-UiLog "Loading users from $Path ..."
    $users = Import-UsersJsonFile -Path $Path -SkipAdEnrichment:$SkipAdEnrichment
    $script:AllUsers.Clear()
    foreach ($u in $users) { $script:AllUsers.Add($u) }
    $script:CheckedIds.Clear()
    $script:txtUsersPath.Text = $Path
    Refresh-UserList
    Write-UiLog ("Loaded {0} user(s)." -f $script:AllUsers.Count) -Level Success
}

function Get-SelectedInvitees {
    Sync-CheckedFromVisibleList
    $selected = @()
    foreach ($user in $script:AllUsers) {
        if ($script:CheckedIds.Contains($user.Id)) {
            $selected += $user
        }
    }
    return $selected
}

function Invoke-CreateRoom {
    $topic = $script:txtTopic.Text.Trim()
    if (-not $topic) {
        Show-UiMessage -Text 'Enter a room name / topic.' -Icon Warning
        return
    }

    try {
        if (-not $script:IsConnected) {
            Connect-TeamsChatRoomSession
            Update-ConnectionLabel
        }

        $script:btnCreate.Enabled = $false
        [System.Windows.Forms.Application]::DoEvents()

        $description = $script:txtDescription.Text.Trim()

        if ($script:rbEmpty.Checked) {
            $result = New-TeamsEmptyRoom -Topic $topic -Description $description
            $idText = '(provisioning; check Teams shortly)'
            if ($null -ne $result -and $null -ne $result.PSObject.Properties['Id'] -and $result.Id) {
                $idText = [string]$result.Id
            }
            $provider = 'unknown'
            if ($null -ne $result -and $null -ne $result.PSObject.Properties['Provider'] -and $result.Provider) {
                $provider = [string]$result.Provider
            }
            Write-UiLog ("Empty private Team created via {0}. Id: {1}" -f $provider, $idText) -Level Success
            Show-UiMessage -Text ("Empty private Team '{0}' created via {1}.`r`nId: {2}`r`n`r`nIt may take a moment to appear in Teams." -f $topic, $provider, $idText)
        }
        else {
            $invitees = @(Get-SelectedInvitees)
            $result = New-TeamsGroupChatRoom -Topic $topic -Description $description -Invitees $invitees
            $chatId = if ($null -ne $result -and $null -ne $result.PSObject.Properties['Id']) { [string]$result.Id } else { '' }
            $provider = 'Graph'
            if ($null -ne $result -and $null -ne $result.PSObject.Properties['Provider'] -and $result.Provider) {
                $provider = [string]$result.Provider
            }
            $kind = 'group chat'
            if ($null -ne $result -and $null -ne $result.PSObject.Properties['Kind'] -and $result.Kind -eq 'TeamWithMembers') {
                $kind = 'private Team with members'
            }
            Write-UiLog ("{0} created via {1}. Id: {2}" -f $kind, $provider, $chatId) -Level Success
            if ($null -ne $result -and $null -ne $result.PSObject.Properties['WebUrl'] -and $result.WebUrl) {
                Write-UiLog ("Open: {0}" -f $result.WebUrl)
            }
            Show-UiMessage -Text ("Created '{0}' as a {1} via {2} ({3} invitee(s)).`r`nId: {4}" -f $topic, $kind, $provider, $invitees.Count, $chatId)
        }
    }
    catch {
        Write-UiLog $_.Exception.Message -Level Error
        Show-UiMessage -Text $_.Exception.Message -Icon Error
    }
    finally {
        $script:btnCreate.Enabled = $true
    }
}

function Show-MainForm {
    $form = New-Object System.Windows.Forms.Form
    $form.Text = $script:AppTitle
    $form.StartPosition = 'CenterScreen'
    $form.FormBorderStyle = 'FixedDialog'
    $form.MaximizeBox = $false
    $form.MinimizeBox = $true
    $form.ClientSize = New-Object System.Drawing.Size(760, 640)
    $form.Font = New-Object System.Drawing.Font('Segoe UI', 9)

    $script:lblConn = New-Object System.Windows.Forms.Label
    $script:lblConn.Location = New-Object System.Drawing.Point(12, 12)
    $script:lblConn.AutoSize = $true
    $form.Controls.Add($script:lblConn)

    $script:btnConnect = New-Object System.Windows.Forms.Button
    $script:btnConnect.Text = 'Connect'
    $script:btnConnect.Location = New-Object System.Drawing.Point(640, 8)
    $script:btnConnect.Size = New-Object System.Drawing.Size(100, 28)
    $form.Controls.Add($script:btnConnect)

    $lblTopic = New-Object System.Windows.Forms.Label
    $lblTopic.Text = 'Room name / topic'
    $lblTopic.Location = New-Object System.Drawing.Point(12, 48)
    $lblTopic.AutoSize = $true
    $form.Controls.Add($lblTopic)

    $script:txtTopic = New-Object System.Windows.Forms.TextBox
    $script:txtTopic.Location = New-Object System.Drawing.Point(12, 68)
    $script:txtTopic.Size = New-Object System.Drawing.Size(728, 23)
    $form.Controls.Add($script:txtTopic)

    $lblDesc = New-Object System.Windows.Forms.Label
    $lblDesc.Text = 'Description (empty private Team only)'
    $lblDesc.Location = New-Object System.Drawing.Point(12, 98)
    $lblDesc.AutoSize = $true
    $form.Controls.Add($lblDesc)

    $script:txtDescription = New-Object System.Windows.Forms.TextBox
    $script:txtDescription.Location = New-Object System.Drawing.Point(12, 118)
    $script:txtDescription.Size = New-Object System.Drawing.Size(728, 23)
    $form.Controls.Add($script:txtDescription)

    $grpMode = New-Object System.Windows.Forms.GroupBox
    $grpMode.Text = 'Membership'
    $grpMode.Location = New-Object System.Drawing.Point(12, 150)
    $grpMode.Size = New-Object System.Drawing.Size(728, 70)
    $form.Controls.Add($grpMode)

    $script:rbEmpty = New-Object System.Windows.Forms.RadioButton
    $script:rbEmpty.Text = 'Empty room (private Team, you only)'
    $script:rbEmpty.Location = New-Object System.Drawing.Point(16, 28)
    $script:rbEmpty.AutoSize = $true
    $script:rbEmpty.Checked = $true
    $grpMode.Controls.Add($script:rbEmpty)

    $script:rbInvite = New-Object System.Windows.Forms.RadioButton
    $script:rbInvite.Text = 'Invite selected users (group chat)'
    $script:rbInvite.Location = New-Object System.Drawing.Point(360, 28)
    $script:rbInvite.AutoSize = $true
    $grpMode.Controls.Add($script:rbInvite)

    $lblJson = New-Object System.Windows.Forms.Label
    $lblJson.Text = 'Users JSON'
    $lblJson.Location = New-Object System.Drawing.Point(12, 230)
    $lblJson.AutoSize = $true
    $form.Controls.Add($lblJson)

    $script:txtUsersPath = New-Object System.Windows.Forms.TextBox
    $script:txtUsersPath.Location = New-Object System.Drawing.Point(12, 250)
    $script:txtUsersPath.Size = New-Object System.Drawing.Size(620, 23)
    $script:txtUsersPath.ReadOnly = $true
    $form.Controls.Add($script:txtUsersPath)

    $btnBrowse = New-Object System.Windows.Forms.Button
    $btnBrowse.Text = 'Browse...'
    $btnBrowse.Location = New-Object System.Drawing.Point(640, 248)
    $btnBrowse.Size = New-Object System.Drawing.Size(100, 28)
    $form.Controls.Add($btnBrowse)

    $lblFilter = New-Object System.Windows.Forms.Label
    $lblFilter.Text = 'Filter'
    $lblFilter.Location = New-Object System.Drawing.Point(12, 284)
    $lblFilter.AutoSize = $true
    $form.Controls.Add($lblFilter)

    $script:txtFilter = New-Object System.Windows.Forms.TextBox
    $script:txtFilter.Location = New-Object System.Drawing.Point(50, 280)
    $script:txtFilter.Size = New-Object System.Drawing.Size(280, 23)
    $form.Controls.Add($script:txtFilter)

    $script:btnSelectAll = New-Object System.Windows.Forms.Button
    $script:btnSelectAll.Text = 'Select visible'
    $script:btnSelectAll.Location = New-Object System.Drawing.Point(340, 278)
    $script:btnSelectAll.Size = New-Object System.Drawing.Size(110, 28)
    $form.Controls.Add($script:btnSelectAll)

    $script:btnClearSel = New-Object System.Windows.Forms.Button
    $script:btnClearSel.Text = 'Clear selection'
    $script:btnClearSel.Location = New-Object System.Drawing.Point(456, 278)
    $script:btnClearSel.Size = New-Object System.Drawing.Size(110, 28)
    $form.Controls.Add($script:btnClearSel)

    $script:lblCount = New-Object System.Windows.Forms.Label
    $script:lblCount.Text = 'Loaded: 0  |  Showing: 0'
    $script:lblCount.Location = New-Object System.Drawing.Point(580, 284)
    $script:lblCount.AutoSize = $true
    $form.Controls.Add($script:lblCount)

    $script:lblPickerHint = New-Object System.Windows.Forms.Label
    $script:lblPickerHint.Location = New-Object System.Drawing.Point(12, 312)
    $script:lblPickerHint.Size = New-Object System.Drawing.Size(728, 18)
    $form.Controls.Add($script:lblPickerHint)

    $script:lstUsers = New-Object System.Windows.Forms.CheckedListBox
    $script:lstUsers.Location = New-Object System.Drawing.Point(12, 334)
    $script:lstUsers.Size = New-Object System.Drawing.Size(728, 160)
    $script:lstUsers.CheckOnClick = $true
    $script:lstUsers.IntegralHeight = $false
    $form.Controls.Add($script:lstUsers)

    $script:lblSelected = New-Object System.Windows.Forms.Label
    $script:lblSelected.Text = 'Selected: 0'
    $script:lblSelected.Location = New-Object System.Drawing.Point(12, 500)
    $script:lblSelected.AutoSize = $true
    $form.Controls.Add($script:lblSelected)

    $script:btnCreate = New-Object System.Windows.Forms.Button
    $script:btnCreate.Text = 'Create room'
    $script:btnCreate.Location = New-Object System.Drawing.Point(620, 494)
    $script:btnCreate.Size = New-Object System.Drawing.Size(120, 30)
    $form.Controls.Add($script:btnCreate)

    $script:txtLog = New-Object System.Windows.Forms.TextBox
    $script:txtLog.Location = New-Object System.Drawing.Point(12, 532)
    $script:txtLog.Size = New-Object System.Drawing.Size(728, 96)
    $script:txtLog.Multiline = $true
    $script:txtLog.ScrollBars = 'Vertical'
    $script:txtLog.ReadOnly = $true
    $script:txtLog.BackColor = [System.Drawing.Color]::White
    $form.Controls.Add($script:txtLog)

    $script:ListIndexToId = @{}

    $script:btnConnect.Add_Click({
        try {
            Connect-TeamsChatRoomSession
            Update-ConnectionLabel
        }
        catch {
            Write-UiLog $_.Exception.Message -Level Error
            Show-UiMessage -Text $_.Exception.Message -Icon Error
            Update-ConnectionLabel
        }
    })

    $script:rbEmpty.Add_CheckedChanged({ Update-ModeUi })
    $script:rbInvite.Add_CheckedChanged({ Update-ModeUi })

    $btnBrowse.Add_Click({
        $dlg = New-Object System.Windows.Forms.OpenFileDialog
        $dlg.Filter = 'JSON files (*.json)|*.json|All files (*.*)|*.*'
        $dlg.Title = 'Select users JSON'
        if ($script:txtUsersPath.Text) {
            $dlg.InitialDirectory = [System.IO.Path]::GetDirectoryName($script:txtUsersPath.Text)
        }
        if ($dlg.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
            try {
                Load-UsersIntoUi -Path $dlg.FileName
            }
            catch {
                Write-UiLog $_.Exception.Message -Level Error
                Show-UiMessage -Text $_.Exception.Message -Icon Error
            }
        }
    })

    $script:txtFilter.Add_TextChanged({
        Sync-CheckedFromVisibleList
        Refresh-UserList
    })

    $script:lstUsers.Add_ItemCheck({
        param($sender, $e)
        $id = $script:ListIndexToId[$e.Index]
        if (-not $id) { return }
        if ($e.NewValue -eq [System.Windows.Forms.CheckState]::Checked) {
            [void]$script:CheckedIds.Add($id)
        }
        else {
            [void]$script:CheckedIds.Remove($id)
        }
        $script:lblSelected.Text = "Selected: $($script:CheckedIds.Count)"
    })

    $script:btnSelectAll.Add_Click({
        for ($i = 0; $i -lt $script:lstUsers.Items.Count; $i++) {
            $script:lstUsers.SetItemChecked($i, $true)
            $id = $script:ListIndexToId[$i]
            if ($id) { [void]$script:CheckedIds.Add($id) }
        }
        $script:lblSelected.Text = "Selected: $($script:CheckedIds.Count)"
    })

    $script:btnClearSel.Add_Click({
        $script:CheckedIds.Clear()
        for ($i = 0; $i -lt $script:lstUsers.Items.Count; $i++) {
            $script:lstUsers.SetItemChecked($i, $false)
        }
        $script:lblSelected.Text = 'Selected: 0'
    })

    $script:btnCreate.Add_Click({ Invoke-CreateRoom })

    Update-ConnectionLabel
    Update-ModeUi

    $defaultJson = $UsersJsonPath
    if (-not $defaultJson) {
        $beside = Join-Path $PSScriptRoot 'users.json'
        if (Test-Path -LiteralPath $beside) {
            $defaultJson = $beside
        }
    }

    if ($defaultJson) {
        try {
            Load-UsersIntoUi -Path $defaultJson
        }
        catch {
            Write-UiLog $_.Exception.Message -Level Warn
        }
    }
    else {
        Write-UiLog 'Load a users JSON file (see users.sample.json) to populate the picker.'
    }

    [void]$form.ShowDialog()
}

#endregion UI

Show-MainForm
