<#
.SYNOPSIS
    WPF window for one job: find deployed ConfigMgr applications that are newer than the installed copies, make a
    "<App> - LT <version>" collection for the devices below, and deploy the application to it.
.DESCRIPTION
    A thin window over three scripts that must sit in the same folder:

      1. Scan                 Get-AppDeploymentVersionReport.ps1   deployed version vs lowest inventoried version
      2. Create collections   New-AppVersionCollections.ps1        WQL collection, incremental off, 7-day full update
      3. Deploy               New-AppVersionDeployments.ps1        install deployment to that collection

    Scan fills the list. Tick the applications you want, then press Create collections and Deploy. Every action asks
    once for the ticked applications (Yes / No) and works only on them. The log shows what the scripts report: the
    collection name, query and ID, and the deployment ID. The work runs in the background, so the window stays usable.

    Settings are kept in %APPDATA%\AppVersionUpgrade\settings.json (no passwords are stored).
.PARAMETER SiteCode
    Fills the site code box. Default: the saved value.
.PARAMETER SMSProvider
    Fills the SMS Provider box. Default: the saved value.
.EXAMPLE
    powershell.exe -NoProfile -STA -File .\Start-AppVersionUpgrade.ps1
.NOTES
    Needs the ConfigMgr console (the ConfigurationManager module) for steps 2 and 3, read access to the SMS Provider and
    the site database for step 1, and the rights to create collections and deployments for steps 2 and 3.
    Limiting collection: an 8-character ID (site code plus 5 hex digits, for example SMS00001) is used as an ID; anything
    else is used as a name.
#>
[CmdletBinding()]
param(
    [string]$SiteCode,
    [string]$SMSProvider
)

Add-Type -AssemblyName PresentationFramework

if ([System.Threading.Thread]::CurrentThread.ApartmentState -ne 'STA') {
    throw 'Start this script in an STA session: powershell.exe -NoProfile -STA -File .\Start-AppVersionUpgrade.ps1'
}

$scripts = @{
    Scan   = Join-Path $PSScriptRoot 'Get-AppDeploymentVersionReport.ps1'
    Create = Join-Path $PSScriptRoot 'New-AppVersionCollections.ps1'
    Deploy = Join-Path $PSScriptRoot 'New-AppVersionDeployments.ps1'
}
foreach ($k in $scripts.Keys) {
    if (-not (Test-Path -LiteralPath $scripts[$k])) { throw "The script '$($scripts[$k])' must be in the same folder as this script." }
}

# One list row. A class, so that the grid follows a change of a value.
if (-not ('AppVersionUpgradeRow' -as [type])) {
    Add-Type -TypeDefinition @'
using System.ComponentModel;
public class AppVersionUpgradeRow : INotifyPropertyChanged {
    public event PropertyChangedEventHandler PropertyChanged;
    private void N(string n) { PropertyChangedEventHandler h = PropertyChanged; if (h != null) h(this, new PropertyChangedEventArgs(n)); }
    private bool selected; public bool Selected { get { return selected; } set { selected = value; N("Selected"); } }
    private string collection = ""; public string Collection { get { return collection; } set { collection = value; N("Collection"); } }
    private string deployment = ""; public string Deployment { get { return deployment; } set { deployment = value; N("Deployment"); } }
    public string CollectionId = "";
    public string Application { get; set; }
    public string Deployed { get; set; }
    public string Lowest { get; set; }
    public int Below { get; set; }
    public string Status { get; set; }
    public string Match { get; set; }
    public object Data { get; set; }
}
'@
}

$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="App Version Upgrade" Width="1120" Height="800" MinWidth="900" MinHeight="620"
        WindowStartupLocation="CenterScreen">
    <Grid Margin="10">
        <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="*"/>
            <RowDefinition Height="130"/>
            <RowDefinition Height="110"/>
            <RowDefinition Height="Auto"/>
        </Grid.RowDefinitions>

        <GroupBox Grid.Row="0" Header="Site" Padding="6">
            <WrapPanel>
                <StackPanel Margin="0,0,10,0"><TextBlock Text="Site code"/><TextBox x:Name="tbSite" Width="70"/></StackPanel>
                <StackPanel Margin="0,0,10,0"><TextBlock Text="SMS Provider"/><TextBox x:Name="tbProvider" Width="220"/></StackPanel>
                <StackPanel Margin="0,0,10,0"><TextBlock Text="SQL Server (blank = SMS Provider)"/><TextBox x:Name="tbSql" Width="220"/></StackPanel>
                <StackPanel Margin="0,0,10,0"><TextBlock Text="Database (blank = CM_site)"/><TextBox x:Name="tbDb" Width="150"/></StackPanel>
                <StackPanel Margin="0,0,10,0"><TextBlock Text="Application name filter"/><TextBox x:Name="tbFilter" Width="170" Text="*"/></StackPanel>
            </WrapPanel>
        </GroupBox>

        <GroupBox Grid.Row="1" Header="Collections and deployments" Padding="6">
            <WrapPanel>
                <StackPanel Margin="0,0,10,0"><TextBlock Text="Limiting collection (name or ID)"/><TextBox x:Name="tbLimit" Width="230"/></StackPanel>
                <StackPanel Margin="0,0,10,0"><TextBlock Text="Purpose"/>
                    <ComboBox x:Name="cbPurpose" Width="100" SelectedIndex="0"><ComboBoxItem Content="Required"/><ComboBoxItem Content="Available"/></ComboBox></StackPanel>
                <StackPanel Margin="0,0,10,0"><TextBlock Text="Deadline in days"/><TextBox x:Name="tbDays" Width="60" Text="7"/></StackPanel>
                <StackPanel Margin="0,0,10,0"><TextBlock Text="User notification"/>
                    <ComboBox x:Name="cbNotify" Width="190" SelectedIndex="0"><ComboBoxItem Content="DisplayAll"/><ComboBoxItem Content="DisplaySoftwareCenterOnly"/><ComboBoxItem Content="HideAll"/></ComboBox></StackPanel>
                <StackPanel Margin="0,0,10,0"><TextBlock Text="Distribute content to DP group (optional)"/><TextBox x:Name="tbDp" Width="200"/></StackPanel>
                <CheckBox x:Name="cbOutside" Content="Install and restart outside maintenance windows" VerticalAlignment="Bottom" Margin="0,0,0,4"/>
            </WrapPanel>
        </GroupBox>

        <DockPanel Grid.Row="2" Margin="0,8,0,8" LastChildFill="True">
            <Button x:Name="btnScan"   Content="1. Scan"                Width="110" Height="28" Margin="0,0,8,0"/>
            <Button x:Name="btnCreate" Content="2. Create collections"  Width="150" Height="28" Margin="0,0,8,0"/>
            <Button x:Name="btnDeploy" Content="3. Deploy"              Width="110" Height="28" Margin="0,0,8,0"/>
            <Button x:Name="btnExport" Content="Export CSV"              Width="90"  Height="28" Margin="0,0,8,0"/>
            <Button x:Name="btnOpen"   Content="Output folder"          Width="100" Height="28" Margin="0,0,8,0" DockPanel.Dock="Right"/>
            <TextBox x:Name="tbOut" Height="24" VerticalContentAlignment="Center" ToolTip="Folder for the report and result files"/>
        </DockPanel>

        <DataGrid x:Name="grid" Grid.Row="3" AutoGenerateColumns="False" CanUserAddRows="False" SelectionMode="Single"
                  HeadersVisibility="Column" GridLinesVisibility="Horizontal" IsReadOnly="False">
            <DataGrid.Columns>
                <DataGridCheckBoxColumn Header="" Binding="{Binding Selected, UpdateSourceTrigger=PropertyChanged}" Width="28"/>
                <DataGridTextColumn Header="Application" Binding="{Binding Application}" IsReadOnly="True" Width="*"/>
                <DataGridTextColumn Header="Deployed" Binding="{Binding Deployed}" IsReadOnly="True" Width="110"/>
                <DataGridTextColumn Header="Lowest installed" Binding="{Binding Lowest}" IsReadOnly="True" Width="110"/>
                <DataGridTextColumn Header="Installs below" Binding="{Binding Below}" IsReadOnly="True" Width="90"/>
                <DataGridTextColumn Header="Status" Binding="{Binding Status}" IsReadOnly="True" Width="150"/>
                <DataGridTextColumn Header="Match" Binding="{Binding Match}" IsReadOnly="True" Width="110"/>
                <DataGridTextColumn Header="Collection" Binding="{Binding Collection}" IsReadOnly="True" Width="220"/>
                <DataGridTextColumn Header="Deployment" Binding="{Binding Deployment}" IsReadOnly="True" Width="200"/>
            </DataGrid.Columns>
        </DataGrid>

        <TextBox x:Name="tbDetails" Grid.Row="4" Margin="0,8,0,0" IsReadOnly="True" FontFamily="Consolas" FontSize="11"
                 TextWrapping="NoWrap" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Auto"
                 Text="Select an application to see its install command, content, detection, existing deployments and query."/>
        <TextBox x:Name="tbLog" Grid.Row="5" Margin="0,8,0,0" IsReadOnly="True" FontFamily="Consolas" FontSize="11"
                 TextWrapping="NoWrap" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Auto"/>

        <DockPanel Grid.Row="6" Margin="0,8,0,0">
            <ProgressBar x:Name="bar" Width="140" Height="14" IsIndeterminate="True" Visibility="Hidden" DockPanel.Dock="Right"/>
            <TextBlock x:Name="txtStatus" Text="Ready."/>
        </DockPanel>
    </Grid>
</Window>
'@

$window = [Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader ([xml]$xaml)))
$ctl = @{}
foreach ($n in 'tbSite', 'tbProvider', 'tbSql', 'tbDb', 'tbFilter', 'tbLimit', 'cbPurpose', 'tbDays', 'cbNotify', 'tbDp', 'cbOutside',
    'btnScan', 'btnCreate', 'btnDeploy', 'btnExport', 'btnOpen', 'tbOut', 'grid', 'tbDetails', 'tbLog', 'bar', 'txtStatus') {
    $ctl[$n] = $window.FindName($n)
}

# ---------------------------------------------------------------- settings

$settingsPath = Join-Path $env:APPDATA 'AppVersionUpgrade\settings.json'
$fields = @{ Site = 'tbSite'; Provider = 'tbProvider'; Sql = 'tbSql'; Db = 'tbDb'; Limit = 'tbLimit'; Dp = 'tbDp'; Out = 'tbOut' }

function Import-Settings {
    $saved = $null
    if (Test-Path -LiteralPath $settingsPath) { try { $saved = Get-Content -LiteralPath $settingsPath -Raw | ConvertFrom-Json } catch { $saved = $null } }
    foreach ($k in $fields.Keys) { if ($saved -and $saved.PSObject.Properties[$k]) { $ctl[$fields[$k]].Text = [string]$saved.$k } }
    if (-not $ctl.tbOut.Text) { $ctl.tbOut.Text = Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'AppVersionUpgrade' }
    if ($SiteCode) { $ctl.tbSite.Text = $SiteCode }
    if ($SMSProvider) { $ctl.tbProvider.Text = $SMSProvider }
}

function Export-Settings {
    $o = [ordered]@{}
    foreach ($k in $fields.Keys) { $o[$k] = $ctl[$fields[$k]].Text.Trim() }
    try {
        $dir = Split-Path -Parent $settingsPath
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        $o | ConvertTo-Json | Set-Content -LiteralPath $settingsPath -Encoding UTF8
    }
    catch { Write-Log "Settings were not saved: $($_.Exception.Message)" }
}

# ---------------------------------------------------------------- helpers

$script:Rows = New-Object System.Collections.ObjectModel.ObservableCollection[object]
$ctl.grid.ItemsSource = $script:Rows
$script:ReportJson = $null
$script:CollectionRows = @{}     # application -> row that New-AppVersionCollections.ps1 returned
$script:Job = $null

function Write-Log {
    param([string]$Text)
    $ctl.tbLog.AppendText(("{0}  {1}`r`n" -f (Get-Date -Format 'HH:mm:ss'), $Text))
    $ctl.tbLog.ScrollToEnd()
}

function Show-Error {
    param([string]$Text)
    [void][System.Windows.MessageBox]::Show($window, $Text, 'App Version Upgrade', 'OK', 'Warning')
}

function Confirm-Action {
    param([string]$Text)
    return ([System.Windows.MessageBox]::Show($window, $Text, 'App Version Upgrade', 'YesNo', 'Question') -eq 'Yes')
}

function Set-Busy {
    param([bool]$Busy, [string]$Text)
    foreach ($b in 'btnScan', 'btnCreate', 'btnDeploy', 'btnExport') { $ctl[$b].IsEnabled = -not $Busy }
    $ctl.bar.Visibility = if ($Busy) { 'Visible' } else { 'Hidden' }
    if ($Text) { $ctl.txtStatus.Text = $Text }
}

function Get-Connection {
    $site = $ctl.tbSite.Text.Trim()
    $provider = $ctl.tbProvider.Text.Trim()
    if ($site -notmatch '\A[A-Za-z0-9]{3}\z') { throw 'The site code has 3 letters or digits.' }
    if (-not $provider) { throw 'Enter the SMS Provider host name.' }
    return @{ SiteCode = $site; SMSProvider = $provider }
}

function Get-WorkFolder {
    $dir = $ctl.tbOut.Text.Trim()
    if (-not $dir) { throw 'Enter an output folder.' }
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    return $dir
}

function Get-NewestFile {
    param([string]$Folder, [string]$Filter, [datetime]$After)
    Get-ChildItem -LiteralPath $Folder -Filter $Filter -File -ErrorAction SilentlyContinue |
        Where-Object { $_.LastWriteTime -ge $After } | Sort-Object LastWriteTime -Descending | Select-Object -First 1
}

function Get-RowsWhere {
    param([scriptblock]$Filter)
    @($script:Rows | Where-Object { $_.Selected } | Where-Object $Filter)
}

# ---------------------------------------------------------------- background work

$timer = New-Object System.Windows.Threading.DispatcherTimer
$timer.Interval = [TimeSpan]::FromMilliseconds(300)

function Start-Worker {
    # Runs a script with a hashtable of parameters in its own STA runspace. The window shows the messages as they come and
    # calls $OnDone with the objects that the script returned and a flag for a failure.
    param([string]$Title, [string]$ScriptPath, [hashtable]$Parameters, [scriptblock]$OnDone)
    if ($script:Job) { return }
    Set-Busy $true $Title
    Write-Log "== $Title"
    $rs = [runspacefactory]::CreateRunspace()
    $rs.ApartmentState = 'STA'
    $rs.ThreadOptions = 'ReuseThread'
    $rs.Open()
    $ps = [powershell]::Create()
    $ps.Runspace = $rs
    [void]$ps.AddScript({
            param($Path, $Params, $Dir)
            $ErrorActionPreference = 'Stop'
            Set-Location -LiteralPath $Dir
            & $Path @Params
        }).AddArgument($ScriptPath).AddArgument($Parameters).AddArgument($PSScriptRoot)
    $script:Job = @{ Ps = $ps; Rs = $rs; Async = $ps.BeginInvoke(); OnDone = $OnDone; Title = $Title; Seen = @{ Information = 0; Warning = 0; Error = 0 } }
    $timer.Start()
}

$timer.Add_Tick({
        $j = $script:Job
        if (-not $j) { $timer.Stop(); return }
        foreach ($stream in 'Information', 'Warning', 'Error') {
            $items = $j.Ps.Streams.$stream
            while ($j.Seen[$stream] -lt $items.Count) {
                $text = [string]$items[$j.Seen[$stream]]
                $j.Seen[$stream]++
                if ($stream -eq 'Warning') { $text = "WARNING: $text" } elseif ($stream -eq 'Error') { $text = "ERROR: $text" }
                Write-Log $text
            }
        }
        if (-not $j.Async.IsCompleted) { return }
        $timer.Stop()
        $out = @(); $failed = $false
        try { $out = @($j.Ps.EndInvoke($j.Async)) } catch { $failed = $true }
        if ($j.Ps.HadErrors -and $j.Ps.Streams.Error.Count -gt 0) { $failed = $true }
        $j.Ps.Dispose(); $j.Rs.Dispose()
        $script:Job = $null
        Set-Busy $false $(if ($failed) { "$($j.Title): finished with errors. See the log." } else { "$($j.Title): done." })
        try { & $j.OnDone $out $failed } catch { Write-Log "ERROR: $($_.Exception.Message)" }
    })

# ---------------------------------------------------------------- list and details

function Update-Details {
    $row = $ctl.grid.SelectedItem
    if (-not $row -or -not $row.Data) { return }
    $d = $row.Data
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine(("{0}   deployed {1}   lowest installed {2}   highest {3}" -f $d.Application, $d.DeployedVersion, $d.LowestInstalledVersion, $d.HighestInstalledVersion))
    [void]$sb.AppendLine(("Installed versions : {0}" -f $d.InstalledVersions))
    [void]$sb.AppendLine(("Inventory names    : {0}  ({1})" -f $d.InventoryNames, $d.MatchMethod))
    foreach ($dt in @($d.DeploymentTypes)) {
        [void]$sb.AppendLine(("Deployment type    : {0} [{1}] context {2}" -f $dt.Name, $dt.Technology, $dt.ExecutionContext))
        [void]$sb.AppendLine(("  Install          : {0}" -f $dt.InstallCommand))
        [void]$sb.AppendLine(("  Uninstall        : {0}" -f $dt.UninstallCommand))
        [void]$sb.AppendLine(("  Content          : {0}" -f $dt.ContentLocation))
        [void]$sb.AppendLine(("  Detection        : {0}" -f $dt.Detection))
    }
    foreach ($e in @($d.ExistingDeployments)) {
        [void]$sb.AppendLine(("Existing deploy    : {0} {1} -> {2} ({3})" -f $e.Intent, $e.Action, $e.Collection, $e.CollectionID))
    }
    foreach ($q in @($d.CollectionQueries)) { [void]$sb.AppendLine(("Collection query   : {0}" -f $q)) }
    $ctl.tbDetails.Text = $sb.ToString()
}

$ctl.grid.Add_SelectionChanged({ Update-Details })

# ---------------------------------------------------------------- actions

$ctl.btnScan.Add_Click({
        try {
            $conn = Get-Connection
            $work = Get-WorkFolder
            Export-Settings
            $p = $conn.Clone()
            $p.OutputPath = $work
            $p.PassThru = $true
            if ($ctl.tbSql.Text.Trim()) { $p.SqlServer = $ctl.tbSql.Text.Trim() }
            if ($ctl.tbDb.Text.Trim()) { $p.Database = $ctl.tbDb.Text.Trim() }
            if ($ctl.tbFilter.Text.Trim()) { $p.NamePattern = $ctl.tbFilter.Text.Trim() }
            $started = Get-Date
            $script:Scan = @{ Work = $work; Started = $started }
            Start-Worker -Title 'Scan' -ScriptPath $scripts.Scan -Parameters $p -OnDone {
                param($out, $failed)
                $found = @($out | Where-Object { $_.PSObject.Properties['Application'] -and $_.PSObject.Properties['Status'] })
                $script:Rows.Clear()
                $script:CollectionRows = @{}
                foreach ($r in $found) {
                    $row = New-Object AppVersionUpgradeRow
                    $row.Selected = ($r.Status -eq 'UPGRADE NEEDED')
                    $row.Application = [string]$r.Application
                    $row.Deployed = [string]$r.DeployedVersion
                    $row.Lowest = [string]$r.LowestInstalledVersion
                    $row.Below = [int]$r.InstallsBelowDeployed
                    $row.Status = [string]$r.Status
                    $row.Match = [string]$r.MatchMethod
                    $row.Data = $r
                    $script:Rows.Add($row)
                }
                $file = Get-NewestFile -Folder $script:Scan.Work -Filter 'AppDeploymentVersionReport-*.json' -After $script:Scan.Started
                $script:ReportJson = if ($file) { $file.FullName } else { $null }
                $need = @($found | Where-Object { $_.Status -eq 'UPGRADE NEEDED' }).Count
                Write-Log ("{0} deployed application(s), {1} need an upgrade. Report: {2}" -f $found.Count, $need, $(if ($script:ReportJson) { $script:ReportJson } else { 'not written' }))
            }
        }
        catch { Show-Error $_.Exception.Message }
    })

$ctl.btnCreate.Add_Click({
        try {
            if (-not $script:ReportJson) { throw 'Scan first. The report file of the scan is what the collections are made from.' }
            $conn = Get-Connection
            $work = Get-WorkFolder
            $limit = $ctl.tbLimit.Text.Trim()
            if (-not $limit) { throw 'Enter the limiting collection (name or ID). It is required.' }
            $todo = Get-RowsWhere { $_.Status -eq 'UPGRADE NEEDED' -and -not $_.CollectionId }
            if ($todo.Count -eq 0) { throw 'Tick at least one application with the status UPGRADE NEEDED that has no collection yet.' }
            $names = ($todo | ForEach-Object { '{0} - LT {1}' -f $_.Application, $_.Deployed })
            if (-not (Confirm-Action ("Create {0} collection(s) limited to '{1}'?`r`n`r`nQuery rule: devices below the deployed version.`r`nIncremental updates off; full update every 7 days.`r`n`r`n{2}" -f $todo.Count, $limit, ($names -join "`r`n")))) { return }
            Export-Settings
            $p = $conn.Clone()
            $p.ReportPath = $script:ReportJson
            $p.ApplicationName = @($todo | ForEach-Object { $_.Application })
            $p.Force = $true
            $p.OutputPath = $work
            $p.PassThru = $true
            if ($limit -match '\A[A-Za-z0-9]{3}[0-9A-Fa-f]{5}\z') { $p.LimitingCollectionId = $limit.ToUpperInvariant() } else { $p.LimitingCollectionName = $limit }
            Start-Worker -Title 'Create collections' -ScriptPath $scripts.Create -Parameters $p -OnDone {
                param($out, $failed)
                foreach ($r in @($out | Where-Object { $_.PSObject.Properties['CollectionName'] -and $_.PSObject.Properties['Outcome'] })) {
                    $row = @($script:Rows | Where-Object { $_.Application -eq $r.Application }) | Select-Object -First 1
                    if (-not $row) { continue }
                    if ($r.CollectionID -and ($r.Outcome -like 'Created*' -or $r.Outcome -eq 'Exists')) {
                        $row.CollectionId = [string]$r.CollectionID
                        $row.Collection = '{0} ({1})' -f $r.CollectionName, $r.CollectionID
                        $script:CollectionRows[[string]$r.Application] = $r
                        Write-Log ("Collection {0} ({1}): {2}" -f $r.CollectionName, $r.CollectionID, $r.Outcome)
                        foreach ($q in @($r.Queries)) { Write-Log "  Query: $q" }
                    }
                    else { $row.Collection = [string]$r.Outcome }
                }
            }
        }
        catch { Show-Error $_.Exception.Message }
    })

$ctl.btnDeploy.Add_Click({
        try {
            $conn = Get-Connection
            $work = Get-WorkFolder
            $todo = Get-RowsWhere { $_.CollectionId -and -not $_.Deployment }
            if ($todo.Count -eq 0) { throw 'Tick at least one application that has a collection and no deployment from this window yet.' }
            $days = 0
            if (-not [int]::TryParse($ctl.tbDays.Text.Trim(), [ref]$days) -or $days -lt 0 -or $days -gt 365) { throw 'The deadline is a number of days from 0 to 365.' }
            $purpose = [string]$ctl.cbPurpose.SelectedItem.Content
            $notify = [string]$ctl.cbNotify.SelectedItem.Content
            $when = if ($purpose -eq 'Required') { "deadline in $days day(s)" } else { 'no deadline' }
            $lines = ($todo | ForEach-Object { '{0}  ->  {1}' -f $_.Application, $_.Collection })
            if (-not (Confirm-Action ("Create {0} {1} install deployment(s), {2}, notification {3}?`r`n`r`n{4}" -f $todo.Count, $purpose, $when, $notify, ($lines -join "`r`n")))) { return }
            Export-Settings

            # The collections file for part 3 holds the rows that this window got from part 2.
            $rowsForFile = @($todo | ForEach-Object { $script:CollectionRows[$_.Application] } | Where-Object { $_ })
            if ($rowsForFile.Count -eq 0) { throw 'No collection result is stored for the ticked applications. Run Create collections first.' }
            $file = Join-Path $work ('AppVersionCollections-{0}-window.json' -f $conn.SiteCode)
            ConvertTo-Json -InputObject @($rowsForFile) -Depth 5 | Set-Content -LiteralPath $file -Encoding UTF8

            $p = $conn.Clone()
            $p.CollectionsPath = $file
            $p.ApplicationName = @($todo | ForEach-Object { $_.Application })
            $p.IncludeExistingCollections = $true
            $p.DeployPurpose = $purpose
            $p.DeadlineDelayDays = $days
            $p.UserNotification = $notify
            $p.Force = $true
            $p.OutputPath = $work
            $p.PassThru = $true
            if ($ctl.cbOutside.IsChecked) { $p.OverrideServiceWindow = $true; $p.RebootOutsideServiceWindow = $true }
            if ($ctl.tbDp.Text.Trim()) { $p.DistributionPointGroupName = $ctl.tbDp.Text.Trim() }
            Start-Worker -Title 'Deploy' -ScriptPath $scripts.Deploy -Parameters $p -OnDone {
                param($out, $failed)
                foreach ($r in @($out | Where-Object { $_.PSObject.Properties['DeploymentID'] -and $_.PSObject.Properties['Outcome'] })) {
                    $row = @($script:Rows | Where-Object { $_.Application -eq $r.Application }) | Select-Object -First 1
                    if (-not $row) { continue }
                    if ($r.Outcome -like 'Created*' -or $r.Outcome -eq 'Exists') {
                        $row.Deployment = '{0}: {1}' -f $r.Outcome, $r.DeploymentID
                        Write-Log ("Deployment {0}: {1} -> {2} ({3}), {4}{5}" -f $r.DeploymentID, $r.Application, $r.CollectionName, $r.CollectionID, $r.Purpose, $(if ($r.Deadline) { ", deadline $($r.Deadline)" } else { '' }))
                    }
                    else { $row.Deployment = [string]$r.Outcome }
                }
            }
        }
        catch { Show-Error $_.Exception.Message }
    })

$ctl.btnExport.Add_Click({
        try {
            if ($script:Rows.Count -eq 0) { throw 'There is nothing to export. Scan first.' }
            $work = Get-WorkFolder
            $path = Join-Path $work ('AppVersionUpgrade-{0}.csv' -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
            $script:Rows | Select-Object Application, Deployed, Lowest, Below, Status, Match, Collection, CollectionId, Deployment |
                Export-Csv -LiteralPath $path -NoTypeInformation -Encoding UTF8
            Write-Log "Exported $path"
        }
        catch { Show-Error $_.Exception.Message }
    })

$ctl.btnOpen.Add_Click({
        try { Start-Process explorer.exe -ArgumentList ('"{0}"' -f (Get-WorkFolder)) }
        catch { Show-Error $_.Exception.Message }
    })

$window.Add_Closing({
        param($sender, $e)
        if ($script:Job -and -not (Confirm-Action 'A task is still running. Close the window anyway?')) { $e.Cancel = $true; return }
        Export-Settings
    })

Import-Settings
$null = $window.ShowDialog()
