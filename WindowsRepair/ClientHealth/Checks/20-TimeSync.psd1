@{
    Id = 'TimeSync'
    Name = 'Time synchronization'
    ColumnTitle = 'Time Sync'
    Description = 'Measures the time difference and checks the time source for the role.'
    Kind = 'Script'
    Script = '..\..\Repair-TimeSync.ps1'
    Default = $true
    DetectsProblems = $true
    CheckParameters = @{ ReportOnly = $true }
    RepairParameters = @{}
    RepairDescription = 'Set the time source for the role, restart W32Time and resync.'
}
