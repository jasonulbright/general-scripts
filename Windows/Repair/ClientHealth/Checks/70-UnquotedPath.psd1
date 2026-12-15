@{
    Id = 'UnquotedPath'
    Name = 'Unquoted program paths (CWE-428)'
    ColumnTitle = 'Unquoted Paths'
    Description = 'Finds unquoted program paths with spaces in services, tasks, Uninstall strings, classes, Run keys and Active Setup.'
    Kind = 'Script'
    Script = '..\..\Find-UnquotedExecutablePath.ps1'
    Default = $true
    DetectsProblems = $true
    CheckParameters = @{}
    RepairParameters = @{ Fix = $true }
    RepairDescription = 'Add quotes to the program paths that name an existing file. A JSON backup is written.'
}
