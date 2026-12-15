@{
    Id = 'OrphanedInstaller'
    Name = 'Orphaned Windows Installer files'
    ColumnTitle = 'Orphaned Installers'
    Description = 'Finds .msi and .msp files in %windir%\Installer that no product or patch uses.'
    Kind = 'Script'
    Script = '..\..\Find-OrphanedInstallerFiles.ps1'
    Default = $true
    DetectsProblems = $true
    CheckParameters = @{}
    RepairParameters = @{ MoveTo = 'C:\WindowsRepair\InstallerOrphans' }
    RepairDescription = 'Move the orphans to C:\WindowsRepair\InstallerOrphans on the target, with a CSV manifest. Nothing is deleted.'
}
