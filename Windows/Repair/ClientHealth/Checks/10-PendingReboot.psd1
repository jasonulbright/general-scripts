@{
    Id = 'PendingReboot'
    Name = 'Pending restart'
    ColumnTitle = 'Pending Restart'
    Description = 'Reports whether a restart is pending, and why.'
    Kind = 'Script'
    Script = '..\..\Get-PendingRebootStatus.ps1'
    Default = $true
    DetectsProblems = $true
    CheckParameters = @{}
    RepairParameters = $null
    ManualAction = 'Restart the computer in a maintenance window.'
}
