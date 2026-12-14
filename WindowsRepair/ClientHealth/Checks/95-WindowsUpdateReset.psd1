@{
    Id = 'WindowsUpdateReset'
    Name = 'Windows Update components reset'
    Description = 'On-demand action. It has no health test: the scan shows the plan.'
    Kind = 'Script'
    Script = '..\..\Reset-WindowsUpdateComponents.ps1'
    Default = $false
    DetectsProblems = $false
    CheckParameters = @{ WhatIf = $true }
    RepairParameters = @{}
    RepairDescription = 'Reset BITS, Windows Update and the catroot2 and SoftwareDistribution folders, then start an update scan.'
}
