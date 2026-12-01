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
    "Add from list..." resolves SAM/email lines through AD (and Entra ids through
    Graph when connected) and appends them to the persisted users JSON.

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
    param([Parameter(Mandatory)][string]$UserIdOrUpn)
    $escaped = $UserIdOrUpn.Replace("'", "''")
    return "https://graph.microsoft.com/v1.0/users('$escaped')"
}

function Get-UserKey {
    param([Parameter(Mandatory)]$User)
    if ($User.Id) { return [string]$User.Id }
    if ($User.Upn) { return [string]$User.Upn }
    if ($User.SamAccountName) { return [string]$User.SamAccountName }
    throw 'User entry has no id, upn, or samAccountName.'
}

function Get-UserBindTarget {
    param([Parameter(Mandatory)]$User)
    if ($User.Id -and (Test-GuidString -Value $User.Id)) {
        return [string]$User.Id
    }
    if ($User.Upn) { return [string]$User.Upn }
    if ($User.Mail) { return [string]$User.Mail }
    if ($User.Id) { return [string]$User.Id }
    throw ("No Graph bind target for '{0}'." -f $User.DisplayName)
}

function New-ConversationMember {
    param(
        [Parameter(Mandatory)][string]$UserIdOrUpn,
        [string[]]$Roles = @('owner')
    )

    return @{
        '@odata.type'      = '#microsoft.graph.aadUserConversationMember'
        roles              = @($Roles)
        'user@odata.bind'  = (Get-UserBindUri -UserIdOrUpn $UserIdOrUpn)
    }
}

function Initialize-ActiveDirectoryModule {
    if (-not (Get-Module -ListAvailable -Name ActiveDirectory)) {
        throw 'RSAT ActiveDirectory module is not installed. Install "RSAT: Active Directory Domain Services and Lightweight Directory Services Tools".'
    }
    Import-Module ActiveDirectory -ErrorAction Stop
}

function ConvertTo-NormalizedIdentityToken {
    param([Parameter(Mandatory)][string]$RawLine)

    $line = $RawLine.Trim()
    if (-not $line) { return $null }
    if ($line.StartsWith('#')) { return $null }

    # DOMAIN\sam, .\sam, contoso/sam
    if ($line -match '^[^\s@]+[\\/]([^\s@]+)$') {
        return [pscustomobject]@{ Kind = 'Sam'; Value = $Matches[1] }
    }

    if (Test-GuidString -Value $line) {
        return [pscustomobject]@{ Kind = 'Guid'; Value = $line }
    }

    if ($line -match '@') {
        return [pscustomobject]@{ Kind = 'UpnOrMail'; Value = $line }
    }

    return [pscustomobject]@{ Kind = 'Sam'; Value = $line }
}

function Resolve-AdUserFromToken {
    param([Parameter(Mandatory)]$Token)

    Initialize-ActiveDirectoryModule
    $props = @('DisplayName', 'UserPrincipalName', 'Mail', 'SamAccountName', 'ObjectGUID', 'Enabled')

    $adUser = $null
    switch ($Token.Kind) {
        'Sam' {
            $adUser = Get-ADUser -Identity $Token.Value -Properties $props -ErrorAction SilentlyContinue
            if ($null -eq $adUser) {
                $escaped = $Token.Value.Replace("'", "''")
                $adUser = Get-ADUser -Filter "SamAccountName -eq '$escaped'" -Properties $props -ErrorAction SilentlyContinue |
                    Select-Object -First 1
            }
        }
        'UpnOrMail' {
            $escaped = $Token.Value.Replace("'", "''")
            $adUser = Get-ADUser -Filter "UserPrincipalName -eq '$escaped' -or Mail -eq '$escaped'" -Properties $props -ErrorAction SilentlyContinue |
                Select-Object -First 1
        }
        'Guid' {
            $adUser = Get-ADUser -Identity $Token.Value -Properties $props -ErrorAction SilentlyContinue
        }
    }

    if ($null -eq $adUser) {
        throw ("AD user not found for '{0}'." -f $Token.Value)
    }

    return $adUser
}

function Resolve-EntraIdByUpn {
    param([Parameter(Mandatory)][string]$Upn)

    if (-not $script:GraphReady) {
        return $null
    }

    try {
        $raw = Invoke-MgGraphRequest -Method GET -Uri ("https://graph.microsoft.com/v1.0/users/{0}?`$select=id,userPrincipalName,displayName,mail" -f [uri]::EscapeDataString($Upn)) -ErrorAction Stop
        if ($raw -is [hashtable]) { $raw = [pscustomobject]$raw }
        if ($raw.id) {
            return [pscustomobject]@{
                Id          = [string]$raw.id
                Upn         = [string]$raw.userPrincipalName
                DisplayName = [string]$raw.displayName
                Mail        = [string]$raw.mail
            }
        }
    }
    catch {
        Write-UiLog ("Entra lookup failed for {0}: {1}" -f $Upn, $_.Exception.Message) -Level Warn
    }
    return $null
}

function ConvertFrom-AdUserToPickerUser {
    param(
        [Parameter(Mandatory)]$AdUser,
        [string]$Role = 'owner'
    )

    $upn = [string]$AdUser.UserPrincipalName
    $mail = if ($AdUser.Mail) { [string]$AdUser.Mail } else { $null }
    $displayName = if ($AdUser.DisplayName) { [string]$AdUser.DisplayName } else { $upn }
    $sam = [string]$AdUser.SamAccountName

    $entraId = $null
    if ($upn) {
        $entra = Resolve-EntraIdByUpn -Upn $upn
        if ($null -ne $entra -and $entra.Id) {
            $entraId = $entra.Id
            if ($entra.DisplayName) { $displayName = $entra.DisplayName }
            if ($entra.Upn) { $upn = $entra.Upn }
            if ($entra.Mail) { $mail = $entra.Mail }
        }
    }

    # Prefer Entra object ID for Graph chat binds. On-prem ObjectGUID is not the Entra id.
    if (-not $entraId) {
        Write-UiLog ("No Entra object id yet for {0}; JSON will keep UPN and Graph can bind by UPN." -f $sam) -Level Warn
    }

    return [pscustomobject]@{
        Id             = $entraId
        DisplayName    = $displayName
        Upn            = $upn
        Mail           = $mail
        SamAccountName = $sam
        Role           = $Role.ToLowerInvariant()
    }
}

function Get-DefaultUsersJsonPath {
    if ($script:txtUsersPath -and $script:txtUsersPath.Text.Trim()) {
        return $script:txtUsersPath.Text.Trim()
    }
    if ($UsersJsonPath) {
        return $UsersJsonPath
    }
    return (Join-Path $PSScriptRoot 'users.json')
}

function Save-UsersJsonFile {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Users
    )

    $export = foreach ($user in $Users) {
        $row = [ordered]@{}
        if ($user.Id) { $row['id'] = [string]$user.Id }
        if ($user.DisplayName) { $row['displayName'] = [string]$user.DisplayName }
        if ($user.Upn) { $row['upn'] = [string]$user.Upn }
        if ($user.Mail) { $row['mail'] = [string]$user.Mail }
        if ($user.SamAccountName) { $row['samAccountName'] = [string]$user.SamAccountName }
        if ($user.Role -and $user.Role -ne 'owner') { $row['role'] = [string]$user.Role }
        [pscustomobject]$row
    }

    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }

    $json = ConvertTo-Json -InputObject @($export) -Depth 4
    # Windows PowerShell 5.1 unwraps a single-element array to an object.
    if (@($export).Count -eq 1 -and $json -notmatch '^\s*\[') {
        $json = '[' + $json + ']'
    }
    Set-Content -LiteralPath $Path -Value $json -Encoding UTF8
}

function Import-IdentityLines {
    param(
        [Parameter(Mandatory)][string]$Text,
        [string]$Role = 'owner'
    )

    $lines = $Text -split '\r?\n' | ForEach-Object { $_.Trim() } | Where-Object { $_ }
    if ($lines.Count -eq 0) {
        throw 'Paste or load at least one SAM account name, email/UPN, or GUID per line.'
    }

    Initialize-ActiveDirectoryModule

    $resolved = [System.Collections.Generic.List[object]]::new()
    $failures = [System.Collections.Generic.List[string]]::new()

    foreach ($line in $lines) {
        try {
            $token = ConvertTo-NormalizedIdentityToken -RawLine $line
            if ($null -eq $token) { continue }
            $adUser = Resolve-AdUserFromToken -Token $token
            $pickerUser = ConvertFrom-AdUserToPickerUser -AdUser $adUser -Role $Role
            $resolved.Add($pickerUser)
            Write-UiLog ("Resolved {0} -> {1}" -f $line, (Get-UserLabel -User $pickerUser)) -Level Success
        }
        catch {
            $failures.Add(('{0}: {1}' -f $line, $_.Exception.Message))
            Write-UiLog ("Failed to resolve '{0}': {1}" -f $line, $_.Exception.Message) -Level Warn
        }
    }

    return [pscustomobject]@{
        Users    = $resolved.ToArray()
        Failures = $failures.ToArray()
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

    $idTrimmed = if ($id) { $id.Trim() } else { $null }
    if ($idTrimmed -and -not (Test-GuidString -Value $idTrimmed)) {
        # Non-GUID id values are treated as SAM tokens for later AD resolution.
        if (-not $sam) { $sam = $idTrimmed }
        $idTrimmed = $null
    }

    if (-not $idTrimmed -and -not $upn -and -not $sam -and -not $mail) {
        throw "Each JSON user needs an Entra 'id' GUID, upn, mail, or samAccountName. Bad entry: $($InputObject | ConvertTo-Json -Compress)"
    }

    return [pscustomobject]@{
        Id             = $idTrimmed
        DisplayName    = if ($displayName) { $displayName.Trim() } else { $null }
        Upn            = if ($upn) { $upn.Trim() } else { $null }
        Mail           = if ($mail) { $mail.Trim() } else { $null }
        SamAccountName = if ($sam) { $sam.Trim() } else { $null }
        Role           = $role.ToLowerInvariant()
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
            $user.DisplayName = if ($user.Upn) { $user.Upn } elseif ($user.SamAccountName) { $user.SamAccountName } else { $user.Id }
        }
        $list.Add($user)
    }

    return $list
}

function Get-UserLabel {
    param([Parameter(Mandatory)]$User)
    $name = if ($User.DisplayName) { $User.DisplayName } elseif ($User.SamAccountName) { $User.SamAccountName } else { 'User' }
    $secondary = if ($User.Upn) { $User.Upn } elseif ($User.Mail) { $User.Mail } elseif ($User.SamAccountName) { $User.SamAccountName } else { $User.Id }
    return '{0}  <{1}>' -f $name, $secondary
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
        (New-ConversationMember -UserIdOrUpn $script:CurrentUserId -Roles @('owner'))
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
    $memberMap[$script:CurrentUserId] = (New-ConversationMember -UserIdOrUpn $script:CurrentUserId -Roles @('owner'))

    foreach ($user in $Invitees) {
        $bindTarget = Get-UserBindTarget -User $user
        if ($script:CurrentUserId -and ($bindTarget -eq $script:CurrentUserId)) { continue }
        if ($script:CurrentUserUpn -and ($bindTarget -eq $script:CurrentUserUpn)) { continue }
        $roles = if ($user.Role -eq 'guest') { @('guest') } else { @('owner') }
        $memberMap[$bindTarget] = (New-ConversationMember -UserIdOrUpn $bindTarget -Roles $roles)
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
            $key = Get-UserKey -User $user
            $script:ListIndexToId[$visibleIndex] = $key
            if ($script:CheckedIds.Contains($key)) {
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
        $key = Get-UserKey -User $user
        if ($script:CheckedIds.Contains($key)) {
            $selected += $user
        }
    }
    return $selected
}

function Merge-ImportedUsersIntoPicker {
    param(
        [Parameter(Mandatory)][object[]]$Users,
        [switch]$SelectImported
    )

    $added = 0
    $updated = 0
    foreach ($incoming in $Users) {
        $incomingKey = Get-UserKey -User $incoming
        $existing = $null
        foreach ($current in $script:AllUsers) {
            $currentKey = Get-UserKey -User $current
            $sameSam = $incoming.SamAccountName -and $current.SamAccountName -and ($incoming.SamAccountName -eq $current.SamAccountName)
            $sameUpn = $incoming.Upn -and $current.Upn -and ($incoming.Upn -eq $current.Upn)
            if (($currentKey -eq $incomingKey) -or $sameSam -or $sameUpn) {
                $existing = $current
                break
            }
        }

        if ($null -eq $existing) {
            $script:AllUsers.Add($incoming)
            $added++
            if ($SelectImported) {
                [void]$script:CheckedIds.Add($incomingKey)
            }
        }
        else {
            if ($incoming.Id -and -not $existing.Id) { $existing.Id = $incoming.Id }
            if ($incoming.DisplayName) { $existing.DisplayName = $incoming.DisplayName }
            if ($incoming.Upn) { $existing.Upn = $incoming.Upn }
            if ($incoming.Mail) { $existing.Mail = $incoming.Mail }
            if ($incoming.SamAccountName) { $existing.SamAccountName = $incoming.SamAccountName }
            if ($incoming.Role) { $existing.Role = $incoming.Role }
            $updated++
            if ($SelectImported) {
                [void]$script:CheckedIds.Add((Get-UserKey -User $existing))
            }
        }
    }

    Refresh-UserList
    return [pscustomobject]@{ Added = $added; Updated = $updated }
}

function Show-ImportUsersDialog {
    param([System.Windows.Forms.Form]$Owner)

    $dialog = New-Object System.Windows.Forms.Form
    $dialog.Text = 'Add users from list'
    $dialog.StartPosition = 'CenterParent'
    $dialog.FormBorderStyle = 'FixedDialog'
    $dialog.MaximizeBox = $false
    $dialog.MinimizeBox = $false
    $dialog.ClientSize = New-Object System.Drawing.Size(560, 420)
    $dialog.Font = New-Object System.Drawing.Font('Segoe UI', 9)
    if ($Owner) { $dialog.Owner = $Owner }

    $lbl = New-Object System.Windows.Forms.Label
    $lbl.Text = "One identity per line: SAM (u29999std), DOMAIN\user, email/UPN, or GUID.`r`nResolved through RSAT ActiveDirectory, then Entra id via Graph when connected."
    $lbl.Location = New-Object System.Drawing.Point(12, 12)
    $lbl.Size = New-Object System.Drawing.Size(536, 40)
    $dialog.Controls.Add($lbl)

    $txt = New-Object System.Windows.Forms.TextBox
    $txt.Location = New-Object System.Drawing.Point(12, 56)
    $txt.Size = New-Object System.Drawing.Size(536, 280)
    $txt.Multiline = $true
    $txt.ScrollBars = 'Both'
    $txt.AcceptsReturn = $true
    $txt.WordWrap = $false
    $txt.Font = New-Object System.Drawing.Font('Consolas', 10)
    $dialog.Controls.Add($txt)

    $btnLoadTxt = New-Object System.Windows.Forms.Button
    $btnLoadTxt.Text = 'Load .txt...'
    $btnLoadTxt.Location = New-Object System.Drawing.Point(12, 348)
    $btnLoadTxt.Size = New-Object System.Drawing.Size(100, 28)
    $dialog.Controls.Add($btnLoadTxt)

    $chkSelect = New-Object System.Windows.Forms.CheckBox
    $chkSelect.Text = 'Check imported users in picker'
    $chkSelect.Location = New-Object System.Drawing.Point(130, 352)
    $chkSelect.AutoSize = $true
    $chkSelect.Checked = $true
    $dialog.Controls.Add($chkSelect)

    $btnOk = New-Object System.Windows.Forms.Button
    $btnOk.Text = 'Resolve and add'
    $btnOk.Location = New-Object System.Drawing.Point(340, 348)
    $btnOk.Size = New-Object System.Drawing.Size(110, 28)
    $btnOk.DialogResult = [System.Windows.Forms.DialogResult]::None
    $dialog.Controls.Add($btnOk)

    $btnCancel = New-Object System.Windows.Forms.Button
    $btnCancel.Text = 'Cancel'
    $btnCancel.Location = New-Object System.Drawing.Point(458, 348)
    $btnCancel.Size = New-Object System.Drawing.Size(90, 28)
    $btnCancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $dialog.Controls.Add($btnCancel)
    $dialog.CancelButton = $btnCancel

    $btnLoadTxt.Add_Click({
        $ofd = New-Object System.Windows.Forms.OpenFileDialog
        $ofd.Filter = 'Text files (*.txt)|*.txt|All files (*.*)|*.*'
        $ofd.Title = 'Load identity list'
        if ($ofd.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
            $txt.Text = Get-Content -LiteralPath $ofd.FileName -Raw -Encoding UTF8
        }
    }.GetNewClosure())

    $btnOk.Add_Click({
        try {
            if ([string]::IsNullOrWhiteSpace($txt.Text)) {
                Show-UiMessage -Text 'Paste at least one identity per line, or load a .txt file.' -Icon Warning
                return
            }

            $btnOk.Enabled = $false
            [System.Windows.Forms.Application]::DoEvents()

            $result = Import-IdentityLines -Text $txt.Text
            if ($result.Users.Count -eq 0) {
                $detail = if ($result.Failures.Count) { ($result.Failures -join "`r`n") } else { 'No resolvable lines.' }
                Show-UiMessage -Text ("No users were resolved.`r`n`r`n{0}" -f $detail) -Icon Warning
                return
            }

            $merge = Merge-ImportedUsersIntoPicker -Users $result.Users -SelectImported:$chkSelect.Checked
            $path = Get-DefaultUsersJsonPath
            Save-UsersJsonFile -Path $path -Users @($script:AllUsers)
            $script:txtUsersPath.Text = $path

            $summary = "Added $($merge.Added), updated $($merge.Updated). Saved to:`r`n$path"
            if ($result.Failures.Count -gt 0) {
                $summary += "`r`n`r`nFailed ($($result.Failures.Count)):`r`n" + ($result.Failures -join "`r`n")
            }
            Write-UiLog $summary -Level Success
            Show-UiMessage -Text $summary
            $dialog.DialogResult = [System.Windows.Forms.DialogResult]::OK
            $dialog.Close()
        }
        catch {
            Write-UiLog $_.Exception.Message -Level Error
            Show-UiMessage -Text $_.Exception.Message -Icon Error
        }
        finally {
            $btnOk.Enabled = $true
        }
    }.GetNewClosure())

    [void]$dialog.ShowDialog()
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
    $script:txtUsersPath.Size = New-Object System.Drawing.Size(500, 23)
    $script:txtUsersPath.ReadOnly = $true
    $form.Controls.Add($script:txtUsersPath)

    $btnBrowse = New-Object System.Windows.Forms.Button
    $btnBrowse.Text = 'Browse...'
    $btnBrowse.Location = New-Object System.Drawing.Point(520, 248)
    $btnBrowse.Size = New-Object System.Drawing.Size(90, 28)
    $form.Controls.Add($btnBrowse)

    $btnImport = New-Object System.Windows.Forms.Button
    $btnImport.Text = 'Add from list...'
    $btnImport.Location = New-Object System.Drawing.Point(618, 248)
    $btnImport.Size = New-Object System.Drawing.Size(122, 28)
    $form.Controls.Add($btnImport)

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
        $dlg.Filter = 'JSON files (*.json)|*.json|Text files (*.txt)|*.txt|All files (*.*)|*.*'
        $dlg.Title = 'Select users JSON or identity .txt'
        if ($script:txtUsersPath.Text) {
            $dlg.InitialDirectory = [System.IO.Path]::GetDirectoryName($script:txtUsersPath.Text)
        }
        if ($dlg.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
            try {
                if ([System.IO.Path]::GetExtension($dlg.FileName) -eq '.txt') {
                    $raw = Get-Content -LiteralPath $dlg.FileName -Raw -Encoding UTF8
                    $result = Import-IdentityLines -Text $raw
                    if ($result.Users.Count -eq 0) {
                        throw ("No users resolved from {0}" -f $dlg.FileName)
                    }
                    $merge = Merge-ImportedUsersIntoPicker -Users $result.Users -SelectImported
                    $path = Get-DefaultUsersJsonPath
                    Save-UsersJsonFile -Path $path -Users @($script:AllUsers)
                    $script:txtUsersPath.Text = $path
                    Write-UiLog ("Imported from txt: added {0}, updated {1}. Saved {2}" -f $merge.Added, $merge.Updated, $path) -Level Success
                    if ($result.Failures.Count -gt 0) {
                        Show-UiMessage -Text ("Imported with failures:`r`n" + ($result.Failures -join "`r`n")) -Icon Warning
                    }
                }
                else {
                    Load-UsersIntoUi -Path $dlg.FileName
                }
            }
            catch {
                Write-UiLog $_.Exception.Message -Level Error
                Show-UiMessage -Text $_.Exception.Message -Icon Error
            }
        }
    })

    $btnImport.Add_Click({
        Show-ImportUsersDialog -Owner $form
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
        Write-UiLog 'Load users.json, Browse a file, or use Add from list... (SAM/email lines via AD).'
    }

    [void]$form.ShowDialog()
}

#endregion UI

Show-MainForm
