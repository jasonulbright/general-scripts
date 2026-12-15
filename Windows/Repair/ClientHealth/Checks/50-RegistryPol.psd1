@{
    Id = 'RegistryPol'
    Name = 'Group Policy Registry.pol'
    ColumnTitle = 'Registry.pol'
    Description = 'Reads the machine Registry.pol file and checks each entry.'
    Kind = 'Script'
    Script = '..\..\Repair-RegistryPol.ps1'
    Default = $true
    DetectsProblems = $true
    CheckParameters = @{ ReportOnly = $true }
    RepairParameters = @{}
    RepairDescription = 'Back up and delete the corrupt file, run gpupdate /force, start the ConfigMgr policy and scan cycles.'
}
