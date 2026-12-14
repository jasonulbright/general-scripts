#Requires -Version 5.1
<#
.SYNOPSIS
    Opens the client health window: select targets and checks, scan with no change, look
    at the grid, select rows and repair them, export the report.

.DESCRIPTION
    A WPF window on top of ClientHealth.psm1. The scan and the repair run in a background
    runspace, so the window stays usable. Cancel stops the run before the next check.

    Targets: this computer, names or FQDNs, a TXT or CSV list file, an AD group (nested
    groups included) or an OU (child OUs included when the box is ticked). An alternate
    credential is optional.

    Repair: tick the rows in the Repair column (only rows with an automatic repair can be
    ticked), then click Repair selected. With Dry run (WhatIf), the scripts report what
    they would change and change nothing. After a real repair, the tool checks the
    repaired rows again and replaces them in the grid.

.PARAMETER ComputerName
    Names to put in the names box.

.PARAMETER ComputerListPath
    List file to put in the list box.

.PARAMETER ADGroup
    AD group to put in the group box.

.PARAMETER SearchBase
    OU to put in the OU box.

.PARAMETER Server
    Domain controller or domain for the AD search.

.EXAMPLE
    .\Start-ClientHealthGui.ps1

.EXAMPLE
    .\Start-ClientHealthGui.ps1 -SearchBase 'OU=Workstations,DC=contoso,DC=com'

.NOTES
    Proof of concept. Windows PowerShell 5.1 and PowerShell 7 on Windows. No module or DLL
    outside Windows is necessary.
#>
[CmdletBinding()]
param(
    [string[]]$ComputerName,
    [string]$ComputerListPath,
    [string]$ADGroup,
    [string]$SearchBase,
    [string]$Server
)

$ErrorActionPreference = 'Stop'

# WPF needs a single-threaded apartment. Start again in STA when this host is MTA.
if ([System.Threading.Thread]::CurrentThread.GetApartmentState() -ne [System.Threading.ApartmentState]::STA) {
    $strExe = (Get-Process -Id $PID).Path
    $listArg = New-Object -TypeName 'System.Collections.Generic.List[string]'
    $listArg.AddRange([string[]]@('-NoProfile', '-ExecutionPolicy', 'Bypass', '-STA', '-File', $PSCommandPath))
    foreach ($objPair in $PSBoundParameters.GetEnumerator()) {
        foreach ($strValue in @($objPair.Value)) {
            $listArg.Add(('-{0}' -f $objPair.Key))
            $listArg.Add([string]$strValue)
        }
    }
    Start-Process -FilePath $strExe -ArgumentList ($listArg | ForEach-Object -Process { if ($_ -match '\s') { '"{0}"' -f $_ } else { $_ } })
    return
}

Add-Type -AssemblyName 'PresentationFramework', 'PresentationCore', 'WindowsBase', 'System.Xaml'
Add-Type -AssemblyName 'System.Windows.Forms'

$strModulePath = Join-Path -Path $PSScriptRoot -ChildPath 'ClientHealth.psm1'
Import-Module -Name $strModulePath -Force -Verbose:$false

#region Window

[xml]$xmlWindow = Get-Content -LiteralPath (Join-Path -Path $PSScriptRoot -ChildPath 'ClientHealthWindow.xaml') -Raw
$objReader = New-Object -TypeName 'System.Xml.XmlNodeReader' -ArgumentList @($xmlWindow)
$winMain = [Windows.Markup.XamlReader]::Load($objReader)

$hashUi = @{}
foreach ($objNode in $xmlWindow.SelectNodes('//*[@*[local-name()="Name"]]')) {
    $strName = $objNode.Attributes | Where-Object -FilterScript { $_.LocalName -eq 'Name' } | Select-Object -First 1 -ExpandProperty 'Value'
    $hashUi[$strName] = $winMain.FindName($strName)
}

#endregion

#region Data

# Checks list (two-way binding needs a DataTable).
$tblCheck = New-Object -TypeName 'System.Data.DataTable'
[void]$tblCheck.Columns.Add('Selected', [bool])
[void]$tblCheck.Columns.Add('Id', [string])
[void]$tblCheck.Columns.Add('Name', [string])
[void]$tblCheck.Columns.Add('Description', [string])
$script:arrAllCheck = @(Get-ClientHealthCheck -Id 'All')
foreach ($objCheck in $script:arrAllCheck) {
    $strDescription = $objCheck.Description
    if (-not $objCheck.Default) {
        $strDescription = ('{0} On-demand: not selected by default.' -f $strDescription)
    }
    if (-not $objCheck.Available) {
        $strDescription = ('{0} Not available: {1}' -f $strDescription, $objCheck.UnavailableReason)
    }
    [void]$tblCheck.Rows.Add($objCheck.Default, $objCheck.Id, $objCheck.Name, $strDescription)
}
$hashUi['LstChecks'].ItemsSource = $tblCheck.DefaultView

# The grid: one row for each computer, one column for each check. The columns come from
# the check files at run time, so a check file added to the Checks folder adds a column
# and a removed file drops it. $hashLatest holds the newest result of each computer and
# check; $listResult keeps every result for the report.
$tblMatrix = New-Object -TypeName 'System.Data.DataTable'
$hashUi['GridMatrix'].ItemsSource = $tblMatrix.DefaultView
$script:hashLatest = @{}

$hashCellText = @{
    Healthy = 'Pass'; Repaired = 'Pass'
    Issue = 'Fail'; RepairFailed = 'Fail'
    RebootRequired = 'Restart'; Available = 'On demand'
    NotRun = 'Not run'; Error = 'Error'; Unreachable = 'Offline'
}
$hashCellBrush = @{
    'Pass' = '#E3F4E3'; 'Fail' = '#FFF1CC'; 'Restart' = '#FFF1CC'
    'Error' = '#FBDCDC'; 'Offline' = '#FBDCDC'
    'Not run' = '#ECECEC'; 'On demand' = '#ECECEC'
}

function New-UiStatusColumn {
    # A read-only text column for one check, with the result colors and the finding as tooltip.
    param(
        [int]$Index,
        [string]$Header
    )
    $strTriggers = ($hashCellBrush.GetEnumerator() | ForEach-Object -Process {
            '<DataTrigger Binding="{{Binding [C{0}]}}" Value="{1}"><Setter Property="Background" Value="{2}" /></DataTrigger>' -f $Index, $_.Key, $_.Value
        }) -join ''
    $strStyle = ('<Style xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" TargetType="DataGridCell">' +
        '<Setter Property="Foreground" Value="#1B1B1B" /><Setter Property="ToolTip" Value="{{Binding [T{0}]}}" />' +
        '<Style.Triggers>{1}</Style.Triggers></Style>') -f $Index, $strTriggers
    $objColumn = New-Object -TypeName 'System.Windows.Controls.DataGridTextColumn'
    # A wrapped header keeps the columns narrow, so all checks fit side by side.
    $objTitle = New-Object -TypeName 'System.Windows.Controls.TextBlock'
    $objTitle.Text = $Header
    $objTitle.TextWrapping = 'Wrap'
    $objTitle.MaxWidth = 90
    $objColumn.Header = $objTitle
    $objColumn.Binding = New-Object -TypeName 'System.Windows.Data.Binding' -ArgumentList @(('[C{0}]' -f $Index))
    $objColumn.CellStyle = [Windows.Markup.XamlReader]::Parse($strStyle)
    $objColumn.SortMemberPath = ('C{0}' -f $Index)
    $objColumn.IsReadOnly = $true
    return $objColumn
}

function Get-UiRepairRow {
    # The newest results of one computer that have an automatic repair. On-demand actions
    # ('Available') are not findings, so the window does not run them.
    param([string]$Computer)
    return @($script:hashLatest.Values | Where-Object -FilterScript {
            ($_.ComputerName -eq $Computer) -and $_.CanRepair -and ($_.Status -ne 'Available')
        })
}

function Update-UiMatrix {
    # -KeepSelection keeps the ticks of the user. Without it, every computer with a finding
    # that can be repaired is ticked.
    param([switch]$KeepSelection)
    $hashTick = @{}
    if ($KeepSelection) {
        foreach ($objRow in $tblMatrix.Rows) {
            $hashTick[[string]$objRow['Computer']] = [bool]$objRow['Selected']
        }
    }
    $hashUi['GridMatrix'].ItemsSource = $null
    $hashUi['GridMatrix'].Columns.Clear()
    $tblMatrix.DefaultView.RowFilter = ''
    $tblMatrix.Rows.Clear()
    $tblMatrix.Columns.Clear()
    $hashUi['TxtDetail'].Text = 'Select a computer to read its findings.'

    $arrRun = @($script:arrAllCheck | Where-Object -FilterScript { $script:arrRunCheckId -contains $_.Id })
    $arrLine = @(ConvertTo-ClientHealthMatrix -Result $script:listResult.ToArray() -Check $arrRun)
    if ($arrLine.Count -eq 0) {
        $hashUi['GridMatrix'].ItemsSource = $tblMatrix.DefaultView
        return
    }
    $arrCheckId = @($arrLine[0].PSObject.Properties.Name | Where-Object -FilterScript { @('ComputerName', 'Worst') -notcontains $_ })

    [void]$tblMatrix.Columns.Add('Selected', [bool])
    [void]$tblMatrix.Columns.Add('CanRepair', [bool])
    [void]$tblMatrix.Columns.Add('HasFinding', [bool])
    [void]$tblMatrix.Columns.Add('Computer', [string])
    [void]$tblMatrix.Columns.Add('Search', [string])

    $objTick = [Windows.Markup.XamlReader]::Parse(
        '<DataTemplate xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation">' +
        '<CheckBox IsChecked="{Binding [Selected], Mode=TwoWay, UpdateSourceTrigger=PropertyChanged}" IsEnabled="{Binding [CanRepair]}" ' +
        'HorizontalAlignment="Center" AutomationProperties.Name="Repair this computer" /></DataTemplate>')
    $objColumn = New-Object -TypeName 'System.Windows.Controls.DataGridTemplateColumn'
    $objColumn.Header = 'Repair'
    $objColumn.CellTemplate = $objTick
    $objColumn.SortMemberPath = 'Selected'
    $hashUi['GridMatrix'].Columns.Add($objColumn)

    $objColumn = New-Object -TypeName 'System.Windows.Controls.DataGridTextColumn'
    $objColumn.Header = 'Computer'
    $objColumn.Binding = New-Object -TypeName 'System.Windows.Data.Binding' -ArgumentList @('[Computer]')
    $objColumn.SortMemberPath = 'Computer'
    $objColumn.IsReadOnly = $true
    $hashUi['GridMatrix'].Columns.Add($objColumn)

    for ($i = 0; $i -lt $arrCheckId.Count; $i++) {
        [void]$tblMatrix.Columns.Add(('C{0}' -f $i), [string])
        [void]$tblMatrix.Columns.Add(('T{0}' -f $i), [string])
        $strHeader = $arrCheckId[$i]
        $objCheck = $script:arrAllCheck | Where-Object -FilterScript { $_.Id -eq $arrCheckId[$i] } | Select-Object -First 1
        if ($null -ne $objCheck) {
            $strHeader = $objCheck.ColumnTitle
        }
        $hashUi['GridMatrix'].Columns.Add((New-UiStatusColumn -Index $i -Header $strHeader))
    }

    foreach ($objLine in $arrLine) {
        $strComputer = [string]$objLine.ComputerName
        $boolCanRepair = (@(Get-UiRepairRow -Computer $strComputer).Count -gt 0)
        $boolSelected = $boolCanRepair
        if ($hashTick.ContainsKey($strComputer)) {
            $boolSelected = $boolCanRepair -and $hashTick[$strComputer]
        }
        $listSearch = New-Object -TypeName 'System.Collections.Generic.List[string]'
        $listSearch.Add($strComputer)
        $boolFinding = $false
        $objNew = $tblMatrix.NewRow()
        $objNew['Selected'] = $boolSelected
        $objNew['CanRepair'] = $boolCanRepair
        $objNew['Computer'] = $strComputer
        for ($i = 0; $i -lt $arrCheckId.Count; $i++) {
            $objResult = $script:hashLatest[('{0}|{1}' -f $strComputer, $arrCheckId[$i])]
            if ($null -eq $objResult) {
                continue
            }
            $strText = [string]$hashCellText[[string]$objResult.Status]
            $objNew[('C{0}' -f $i)] = $strText
            $objNew[('T{0}' -f $i)] = [string]$objResult.Finding
            if (@('Pass', 'On demand') -notcontains $strText) {
                $boolFinding = $true
                $listSearch.Add(('{0} {1} {2}' -f $objResult.Check, $strText, $objResult.Finding))
            }
        }
        $objNew['HasFinding'] = $boolFinding
        $objNew['Search'] = ($listSearch -join ' ')
        $tblMatrix.Rows.Add($objNew)
    }
    $hashUi['GridMatrix'].ItemsSource = $tblMatrix.DefaultView
}

function Update-UiDetail {
    # Every result of the selected computer that is not a pass, one paragraph for each.
    $objView = $hashUi['GridMatrix'].SelectedItem
    if ($null -eq $objView) {
        $hashUi['TxtDetail'].Text = 'Select a computer to read its findings.'
        return
    }
    $strComputer = [string]$objView['Computer']
    $arrOpen = @($script:hashLatest.Values | Where-Object -FilterScript {
            ($_.ComputerName -eq $strComputer) -and (@('Healthy', 'Repaired') -notcontains $_.Status)
        } | Sort-Object -Property 'CheckId')
    $listLine = New-Object -TypeName 'System.Collections.Generic.List[string]'
    foreach ($objResult in $arrOpen) {
        $strLine = '{0}: {1}. {2}' -f $objResult.Check, $hashCellText[[string]$objResult.Status], $objResult.Finding
        if (-not [string]::IsNullOrEmpty([string]$objResult.ProposedFix)) {
            $strLine = '{0} Fix: {1}' -f $strLine, $objResult.ProposedFix
        }
        $listLine.Add($strLine)
    }
    if ($listLine.Count -eq 0) {
        $listLine.Add('Every check passed.')
    }
    $hashUi['TxtDetail'].Text = ('{0}{1}{2}' -f $strComputer, [Environment]::NewLine, ($listLine -join [Environment]::NewLine))
}

$script:arrRunCheckId = @()

# All result objects of this window (scan, repair and check after repair), in order.
$script:listResult = New-Object -TypeName 'System.Collections.Generic.List[object]'
$script:objCredential = $null
$script:hashWork = $null

if ($PSBoundParameters.ContainsKey('ComputerName')) {
    $hashUi['TxtNames'].Text = ($ComputerName -join [Environment]::NewLine)
    $hashUi['RbNames'].IsChecked = $true
}
if ($PSBoundParameters.ContainsKey('ComputerListPath')) {
    $hashUi['TxtList'].Text = $ComputerListPath
    $hashUi['RbList'].IsChecked = $true
}
if ($PSBoundParameters.ContainsKey('ADGroup')) {
    $hashUi['TxtGroup'].Text = $ADGroup
    $hashUi['RbGroup'].IsChecked = $true
}
if ($PSBoundParameters.ContainsKey('SearchBase')) {
    $hashUi['TxtOu'].Text = $SearchBase
    $hashUi['RbOu'].IsChecked = $true
}
if ($PSBoundParameters.ContainsKey('Server')) {
    $hashUi['TxtServer'].Text = $Server
}

#endregion

#region Helpers

function Set-UiStatus {
    param([string]$Text)
    $hashUi['TxtStatus'].Text = $Text
}

function Set-UiBusy {
    param([bool]$Busy)
    foreach ($strName in @('BtnScan', 'BtnBrowse', 'BtnSetCred', 'BtnAllChecks', 'BtnNoChecks', 'BtnReloadChecks', 'LstChecks', 'BtnSelectRepairable', 'BtnClearSelection')) {
        $hashUi[$strName].IsEnabled = -not $Busy
    }
    if (-not $Busy) {
        $hashUi['BtnSetCred'].IsEnabled = [bool]$hashUi['CbAltCred'].IsChecked
    }
    $hashUi['BtnRepair'].IsEnabled = (-not $Busy) -and (@($script:hashLatest.Values | Where-Object -FilterScript { $_.CanRepair -and ($_.Status -ne 'Available') }).Count -gt 0)
    $hashUi['BtnExport'].IsEnabled = (-not $Busy) -and ($script:listResult.Count -gt 0)
    $hashUi['BtnCancel'].IsEnabled = $Busy
    $hashUi['GridMatrix'].IsReadOnly = $Busy
    if ($Busy) {
        $hashUi['BarProgress'].Visibility = 'Visible'
        $hashUi['BarProgress'].IsIndeterminate = $true
    } else {
        $hashUi['BarProgress'].IsIndeterminate = $false
        $hashUi['BarProgress'].Visibility = 'Hidden'
    }
}

function Show-UiMessage {
    param(
        [string]$Text,
        [string]$Icon = 'Information',
        [string]$Buttons = 'OK'
    )
    [System.Windows.MessageBox]::Show($winMain, $Text, 'Client health', $Buttons, $Icon)
}

function Get-UiTargetSetting {
    # Reads the target boxes. Returns a hashtable for Resolve-ClientHealthTarget, or
    # $null after a message when a box is empty.
    $hashTarget = @{
        Server = $hashUi['TxtServer'].Text.Trim()
        IncludeDisabled = [bool]$hashUi['CbDisabled'].IsChecked
        Credential = $null
    }
    if ([bool]$hashUi['CbAltCred'].IsChecked) {
        if ($null -eq $script:objCredential) {
            [void](Show-UiMessage -Text 'Click Set to give the alternate credential, or clear the box.' -Icon 'Warning')
            return $null
        }
        $hashTarget['Credential'] = $script:objCredential
    }
    if ([bool]$hashUi['RbNames'].IsChecked) {
        $strText = $hashUi['TxtNames'].Text.Trim()
        if ($strText.Length -eq 0) {
            [void](Show-UiMessage -Text 'Type one or more computer names.' -Icon 'Warning')
            return $null
        }
        $hashTarget['ComputerName'] = @($strText -split '[,;\s]+' | Where-Object -FilterScript { $_.Length -gt 0 })
    } elseif ([bool]$hashUi['RbList'].IsChecked) {
        $strPath = $hashUi['TxtList'].Text.Trim().Trim('"')
        if (($strPath.Length -eq 0) -or -not (Test-Path -LiteralPath $strPath -PathType Leaf)) {
            [void](Show-UiMessage -Text 'Select a list file that exists.' -Icon 'Warning')
            return $null
        }
        $hashTarget['ListPath'] = $strPath
    } elseif ([bool]$hashUi['RbGroup'].IsChecked) {
        $strGroup = $hashUi['TxtGroup'].Text.Trim()
        if ($strGroup.Length -eq 0) {
            [void](Show-UiMessage -Text 'Type the AD group name or distinguished name.' -Icon 'Warning')
            return $null
        }
        $hashTarget['ADGroup'] = $strGroup
    } elseif ([bool]$hashUi['RbOu'].IsChecked) {
        $strOu = $hashUi['TxtOu'].Text.Trim()
        if ($strOu.Length -eq 0) {
            [void](Show-UiMessage -Text 'Type the distinguished name of the OU, for example OU=Workstations,DC=contoso,DC=com.' -Icon 'Warning')
            return $null
        }
        $hashTarget['SearchBase'] = $strOu
        if ([bool]$hashUi['CbChildOu'].IsChecked) {
            $hashTarget['SearchScope'] = 'Subtree'
        } else {
            $hashTarget['SearchScope'] = 'OneLevel'
        }
    }
    return $hashTarget
}

function Get-UiThrottle {
    $intValue = 32
    if (-not [int]::TryParse($hashUi['TxtThrottle'].Text.Trim(), [ref]$intValue) -or ($intValue -lt 1) -or ($intValue -gt 256)) {
        $intValue = 32
        $hashUi['TxtThrottle'].Text = '32'
    }
    return $intValue
}

function Add-UiResultRow {
    # A result for the same computer and check replaces the older one in the grid.
    param([object[]]$Row)
    foreach ($objRow in @($Row | Where-Object -FilterScript { $null -ne $_ })) {
        $script:listResult.Add($objRow)
        $script:hashLatest[('{0}|{1}' -f $objRow.ComputerName, $objRow.CheckId)] = $objRow
    }
}

function Update-UiFilter {
    if ($tblMatrix.Columns.Count -eq 0) {
        return
    }
    $listPart = New-Object -TypeName 'System.Collections.Generic.List[string]'
    $strText = $hashUi['TxtFilter'].Text.Trim()
    if ($strText.Length -gt 0) {
        # Escape the characters that RowFilter treats as special in a LIKE pattern.
        $strSafe = ($strText.Replace("'", "''") -replace '([\[\]\*%])', '[$1]')
        $listPart.Add(("Search LIKE '*{0}*'" -f $strSafe))
    }
    if ([bool]$hashUi['CbOnlyIssues'].IsChecked) {
        $listPart.Add('HasFinding = True')
    }
    try {
        $tblMatrix.DefaultView.RowFilter = ($listPart -join ' AND ')
    } catch {
        $tblMatrix.DefaultView.RowFilter = ''
    }
}

#endregion

#region Background work

$sbWorker = {
    param(
        [hashtable]$State,
        [string]$ModulePath,
        [hashtable]$Job
    )
    try {
        Import-Module -Name $ModulePath -Force -Verbose:$false
        $listOut = New-Object -TypeName 'System.Collections.Generic.List[object]'
        $arrAllCheck = @(Get-ClientHealthCheck -Id 'All')
        $hashRun = @{
            Credential = $Job.Credential
            ThrottleLimit = $Job.ThrottleLimit
            State = $State
        }
        if ($Job.Kind -eq 'Scan') {
            $State['Step'] = 'Building the target list.'
            $hashTarget = $Job.Target
            $arrTarget = @(Resolve-ClientHealthTarget @hashTarget)
            $boolAsked = $hashTarget.ContainsKey('ComputerName') -or $hashTarget.ContainsKey('ListPath') -or $hashTarget.ContainsKey('ADGroup') -or $hashTarget.ContainsKey('SearchBase')
            if ($boolAsked -and ($arrTarget.Count -eq 0)) {
                throw 'The target source returned no computer.'
            }
            $State['Step'] = ('{0} target computer(s).' -f [Math]::Max(1, $arrTarget.Count))
            $arrCheck = @($arrAllCheck | Where-Object -FilterScript { $Job.CheckId -contains $_.Id })
            foreach ($objRow in @(Invoke-ClientHealthScan -ComputerName $arrTarget -Check $arrCheck @hashRun)) {
                $listOut.Add($objRow)
            }
        } else {
            $arrRepair = @(Invoke-ClientHealthRepair -Result $Job.Rows -Check $arrAllCheck @hashRun -WhatIf:$Job.WhatIf -Confirm:$false)
            foreach ($objRow in $arrRepair) {
                $listOut.Add($objRow)
            }
            if ((-not $Job.WhatIf) -and ($arrRepair.Count -gt 0) -and -not [bool]$State['Cancel']) {
                $State['Step'] = 'Check after repair.'
                $arrDoneCheckId = @($arrRepair | ForEach-Object -Process { $_.CheckId } | Select-Object -Unique)
                $arrDoneName = @($arrRepair | Where-Object -FilterScript { -not $_.Local } | ForEach-Object -Process { $_.ComputerName } | Select-Object -Unique)
                foreach ($objCheck in @($arrAllCheck | Where-Object -FilterScript { $arrDoneCheckId -contains $_.Id })) {
                    foreach ($objRow in @(Invoke-ClientHealthCheckRun -Check $objCheck -ComputerName $arrDoneName -Mode 'Check' -Credential $Job.Credential -ThrottleLimit $Job.ThrottleLimit)) {
                        $listOut.Add($objRow)
                    }
                }
            }
        }
        $State['Result'] = $listOut.ToArray()
    } catch {
        $State['ErrorMsg'] = $_.Exception.Message
    } finally {
        $State['Done'] = $true
    }
}

function Start-UiWork {
    param([hashtable]$Job)
    $hashState = [hashtable]::Synchronized(@{
            Step = 'Starting.'
            Log = [System.Collections.ArrayList]::Synchronized((New-Object -TypeName 'System.Collections.ArrayList'))
            Done = $false
            Result = $null
            ErrorMsg = $null
            Cancel = $false
        })
    $objRunspace = [runspacefactory]::CreateRunspace()
    $objRunspace.ApartmentState = 'STA'
    $objRunspace.Open()
    $objPs = [powershell]::Create()
    $objPs.Runspace = $objRunspace
    [void]$objPs.AddScript($sbWorker.ToString()).AddArgument($hashState).AddArgument($strModulePath).AddArgument($Job)
    $objHandle = $objPs.BeginInvoke()
    $script:hashWork = @{
        State = $hashState
        PowerShell = $objPs
        Runspace = $objRunspace
        Handle = $objHandle
        Job = $Job
        Started = Get-Date
    }
    Set-UiBusy -Busy $true
    $timerWork.Start()
}

function Complete-UiWork {
    $timerWork.Stop()
    $hashWork = $script:hashWork
    $script:hashWork = $null
    try {
        [void]$hashWork.PowerShell.EndInvoke($hashWork.Handle)
    } catch {
        Write-Verbose -Message $_.Exception.Message
    }
    $hashWork.PowerShell.Dispose()
    $hashWork.Runspace.Dispose()

    $hashState = $hashWork.State
    $arrRow = @($hashState['Result'])
    if ($hashWork.Job.Kind -eq 'Scan') {
        $script:hashLatest.Clear()
        $script:listResult.Clear()
    }
    Add-UiResultRow -Row $arrRow
    Set-UiBusy -Busy $false
    Update-UiMatrix -KeepSelection:($hashWork.Job.Kind -ne 'Scan')
    Update-UiFilter

    $intSeconds = [int]((Get-Date) - $hashWork.Started).TotalSeconds
    if (-not [string]::IsNullOrEmpty([string]$hashState['ErrorMsg'])) {
        Set-UiStatus -Text ('Stopped: {0}' -f $hashState['ErrorMsg'])
        [void](Show-UiMessage -Text ('The run stopped: {0}' -f $hashState['ErrorMsg']) -Icon 'Error')
        return
    }
    $strKind = 'Scan'
    if ($hashWork.Job.Kind -ne 'Scan') {
        $strKind = 'Repair'
        if ($hashWork.Job.WhatIf) {
            $strKind = 'Dry run'
        }
    }
    $strCancel = ''
    if ([bool]$hashState['Cancel']) {
        $strCancel = ' Cancelled before the end.'
    }
    $intFinding = @($tblMatrix.Rows | Where-Object -FilterScript { [bool]$_['HasFinding'] }).Count
    Set-UiStatus -Text ('{0} complete in {1} s. {2} computer(s), {3} with a finding.{4}' -f $strKind, $intSeconds, $tblMatrix.Rows.Count, $intFinding, $strCancel)
}

$timerWork = New-Object -TypeName 'System.Windows.Threading.DispatcherTimer'
$timerWork.Interval = [TimeSpan]::FromMilliseconds(150)
$timerWork.Add_Tick({
        if ($null -eq $script:hashWork) {
            $timerWork.Stop()
            return
        }
        $hashState = $script:hashWork.State
        Set-UiStatus -Text ([string]$hashState['Step'])
        if ([bool]$hashState['Done']) {
            Complete-UiWork
        }
    })

#endregion

#region Events

$hashUi['CbAltCred'].Add_Click({
        $hashUi['BtnSetCred'].IsEnabled = [bool]$hashUi['CbAltCred'].IsChecked
        if (-not [bool]$hashUi['CbAltCred'].IsChecked) {
            $script:objCredential = $null
            $hashUi['TxtCred'].Text = 'Current account'
        }
    })

$hashUi['BtnSetCred'].Add_Click({
        try {
            $objNew = Get-Credential -Message 'Alternate credential for WinRM and the AD search'
        } catch {
            $objNew = $null
        }
        if ($null -ne $objNew) {
            $script:objCredential = $objNew
            $hashUi['TxtCred'].Text = $objNew.UserName
        }
    })

$hashUi['BtnBrowse'].Add_Click({
        $dlgOpen = New-Object -TypeName 'Microsoft.Win32.OpenFileDialog'
        $dlgOpen.Filter = 'Computer lists (*.txt;*.csv)|*.txt;*.csv|All files (*.*)|*.*'
        if ($dlgOpen.ShowDialog($winMain)) {
            $hashUi['TxtList'].Text = $dlgOpen.FileName
            $hashUi['RbList'].IsChecked = $true
        }
    })

$hashUi['TxtNames'].Add_GotFocus({ $hashUi['RbNames'].IsChecked = $true })
$hashUi['TxtList'].Add_GotFocus({ $hashUi['RbList'].IsChecked = $true })
$hashUi['TxtGroup'].Add_GotFocus({ $hashUi['RbGroup'].IsChecked = $true })
$hashUi['TxtOu'].Add_GotFocus({ $hashUi['RbOu'].IsChecked = $true })

$hashUi['BtnReloadChecks'].Add_Click({
        # Reads the Checks folder again: a file added since the window opened becomes a
        # check (and a column), a removed file goes away.
        $hashKeep = @{}
        foreach ($objRow in $tblCheck.Rows) {
            $hashKeep[[string]$objRow['Id']] = [bool]$objRow['Selected']
        }
        $script:arrAllCheck = @(Get-ClientHealthCheck -Id 'All')
        $tblCheck.Rows.Clear()
        foreach ($objCheck in $script:arrAllCheck) {
            $boolSelected = $objCheck.Default
            if ($hashKeep.ContainsKey($objCheck.Id)) {
                $boolSelected = $hashKeep[$objCheck.Id]
            }
            [void]$tblCheck.Rows.Add($boolSelected, $objCheck.Id, $objCheck.Name, $objCheck.Description)
        }
        Set-UiStatus -Text ('{0} check(s) in the Checks folder.' -f $script:arrAllCheck.Count)
    })

$hashUi['BtnAllChecks'].Add_Click({ foreach ($objRow in $tblCheck.Rows) { $objRow['Selected'] = $true } })
$hashUi['BtnNoChecks'].Add_Click({ foreach ($objRow in $tblCheck.Rows) { $objRow['Selected'] = $false } })

$hashUi['TxtFilter'].Add_TextChanged({ Update-UiFilter })
$hashUi['CbOnlyIssues'].Add_Click({ Update-UiFilter })

$hashUi['BtnSelectRepairable'].Add_Click({ foreach ($objRow in $tblMatrix.Rows) { $objRow['Selected'] = [bool]$objRow['CanRepair'] } })
$hashUi['BtnClearSelection'].Add_Click({ foreach ($objRow in $tblMatrix.Rows) { $objRow['Selected'] = $false } })
$hashUi['GridMatrix'].Add_SelectionChanged({ Update-UiDetail })

$hashUi['BtnScan'].Add_Click({
        $hashTarget = Get-UiTargetSetting
        if ($null -eq $hashTarget) {
            return
        }
        $arrCheckId = @($tblCheck.Rows | Where-Object -FilterScript { [bool]$_['Selected'] } | ForEach-Object -Process { [string]$_['Id'] })
        if ($arrCheckId.Count -eq 0) {
            [void](Show-UiMessage -Text 'Select one or more checks.' -Icon 'Warning')
            return
        }
        $objCredential = $hashTarget['Credential']
        $script:arrRunCheckId = $arrCheckId
        Start-UiWork -Job @{
            Kind = 'Scan'
            Target = $hashTarget
            CheckId = $arrCheckId
            Credential = $objCredential
            ThrottleLimit = (Get-UiThrottle)
        }
    })

$hashUi['BtnRepair'].Add_Click({
        [void]$hashUi['GridMatrix'].CommitEdit()
        $arrRows = @($tblMatrix.Rows | Where-Object -FilterScript { [bool]$_['Selected'] } | ForEach-Object -Process { Get-UiRepairRow -Computer ([string]$_['Computer']) })
        if ($arrRows.Count -eq 0) {
            [void](Show-UiMessage -Text 'Tick the computers to repair in the Repair column.' -Icon 'Information')
            return
        }
        $boolWhatIf = [bool]$hashUi['CbDryRun'].IsChecked
        $listLine = New-Object -TypeName 'System.Collections.Generic.List[string]'
        foreach ($objGroup in @($arrRows | Group-Object -Property 'Check')) {
            $objCheck = $arrAllCheck | Where-Object -FilterScript { $_.Name -eq $objGroup.Name } | Select-Object -First 1
            $strFix = ''
            if ($null -ne $objCheck) {
                $strFix = $objCheck.RepairDescription
            }
            $listLine.Add(('{0} on {1} computer(s): {2}' -f $objGroup.Name, $objGroup.Count, $strFix))
        }
        $strIntro = 'Repair every finding on the ticked computers? The scripts change the computers.'
        if ($boolWhatIf) {
            $strIntro = 'Dry run: the scripts report what they would change and change nothing.'
        }
        $objAnswer = Show-UiMessage -Text ('{0}{1}{1}{2}' -f $strIntro, [Environment]::NewLine, ($listLine -join [Environment]::NewLine)) -Icon 'Question' -Buttons 'OKCancel'
        if ($objAnswer -ne [System.Windows.MessageBoxResult]::OK) {
            return
        }
        $objCredential = $null
        if ([bool]$hashUi['CbAltCred'].IsChecked) {
            $objCredential = $script:objCredential
        }
        Start-UiWork -Job @{
            Kind = 'Repair'
            Rows = $arrRows
            WhatIf = $boolWhatIf
            Credential = $objCredential
            ThrottleLimit = (Get-UiThrottle)
        }
    })

$hashUi['BtnExport'].Add_Click({
        $dlgSave = New-Object -TypeName 'Microsoft.Win32.SaveFileDialog'
        $dlgSave.Filter = 'HTML and CSV report (*.html)|*.html|CSV only (*.csv)|*.csv'
        $dlgSave.FileName = ('ClientHealth-{0}' -f (Get-Date).ToString('yyyyMMdd-HHmmss'))
        $strDefault = Get-ClientHealthDefaultReportPath
        if (-not (Test-Path -LiteralPath $strDefault)) {
            [void](New-Item -Path $strDefault -ItemType Directory -Force)
        }
        $dlgSave.InitialDirectory = $strDefault
        if (-not $dlgSave.ShowDialog($winMain)) {
            return
        }
        $arrFormat = @('Csv', 'Html')
        if ($dlgSave.FilterIndex -eq 2) {
            $arrFormat = @('Csv')
        }
        try {
            $arrRun = @($arrAllCheck | Where-Object -FilterScript { $script:arrRunCheckId -contains $_.Id })
            $arrFile = @(Export-ClientHealthReport -Result $script:listResult.ToArray() -Path $dlgSave.FileName -Format $arrFormat -Check $arrRun)
            Set-UiStatus -Text ('Report: {0}' -f ($arrFile -join '; '))
        } catch {
            [void](Show-UiMessage -Text ('The report was not written: {0}' -f $_.Exception.Message) -Icon 'Error')
        }
    })

$hashUi['BtnCancel'].Add_Click({
        if ($null -ne $script:hashWork) {
            $script:hashWork.State['Cancel'] = $true
            Set-UiStatus -Text 'Cancel requested. The run stops before the next check. A check that runs now finishes.'
            $hashUi['BtnCancel'].IsEnabled = $false
        }
    })

$winMain.Add_Closing({
        param($objSender, $objEvent)
        $null = $objSender
        if ($null -ne $script:hashWork) {
            $objAnswer = Show-UiMessage -Text 'A run is not complete. Close the window and stop the run?' -Icon 'Warning' -Buttons 'YesNo'
            if ($objAnswer -ne [System.Windows.MessageBoxResult]::Yes) {
                $objEvent.Cancel = $true
                return
            }
            $script:hashWork.State['Cancel'] = $true
            try {
                $script:hashWork.PowerShell.Stop()
            } catch {
                Write-Verbose -Message $_.Exception.Message
            }
        }
    })

#endregion

Set-UiBusy -Busy $false
[void]$winMain.ShowDialog()
