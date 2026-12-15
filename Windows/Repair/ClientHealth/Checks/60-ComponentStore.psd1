@{
    Id = 'ComponentStore'
    Name = 'Component store (DISM and SFC)'
    ColumnTitle = 'Component Store'
    Description = 'Runs DISM /CheckHealth.'
    Kind = 'Script'
    Script = '..\..\Repair-ComponentStore.ps1'
    Default = $true
    DetectsProblems = $true
    CheckParameters = @{ WhatIf = $true }
    RepairParameters = @{}
    RepairDescription = 'Run DISM /RestoreHealth, then sfc /scannow. Set a source with -CheckParameter.'
}
