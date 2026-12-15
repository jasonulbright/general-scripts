@{
    Id = 'WmiRepository'
    Name = 'WMI repository'
    ColumnTitle = 'WMI Repo'
    Description = 'Runs winmgmt /verifyrepository and test queries.'
    Kind = 'Script'
    Script = '..\..\Repair-WmiRepository.ps1'
    Default = $true
    DetectsProblems = $true
    CheckParameters = @{ ReportOnly = $true }
    RepairParameters = @{}
    RepairDescription = 'Back up and salvage the WMI repository.'
}
