#Requires -Modules Pester
# The import of the console module in the scripts that run under the Stop preference. The module writes an error while it
# loads when the console saved one site twice. That error must not stop the script when the ConfigMgr cmdlets are there.
# Each test runs the import block of a script with stand-ins. It loads no ConfigMgr module and opens no site drive.

BeforeDiscovery {
    $root = $PSScriptRoot
    $script:Cases = @(Get-ChildItem -LiteralPath $root -Filter '*.ps1' -File -Recurse |
            Where-Object { $_.Name -notlike '*.Tests.ps1' } |
            ForEach-Object {
                if ((Get-Content -LiteralPath $_.FullName -Raw) -match 'Import-Module +(-Name +)?(\$(modulePath|strModulePath)|ConfigurationManager)') {
                    @{ Path = $_.FullName; Name = $_.Name }
                }
            })
}

BeforeAll {
    $script:SavedAdminUi = $env:SMS_ADMIN_UI_PATH
    $bin = Join-Path $TestDrive 'bin'
    [void](New-Item -ItemType Directory -Path (Join-Path $bin 'i386') -Force)
    $script:ModuleFile = Join-Path $bin 'ConfigurationManager.psd1'
    Set-Content -LiteralPath $script:ModuleFile -Encoding Ascii -Value '@{ }'
    $env:SMS_ADMIN_UI_PATH = Join-Path $bin 'i386'

    # The innermost if statement around the import that decides whether the module loads.
    function script:Get-ImportBlock {
        param([string]$Path)
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$null, [ref]$null)
        $imports = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Import-Module' -and $n.Extent.Text -match 'modulePath|strModulePath|ConfigurationManager' }, $true))
        $node = $imports[0]
        while ($node) {
            if ($node -is [System.Management.Automation.Language.IfStatementAst] -and $node.Clauses[0].Item1.Extent.Text -match 'Get-Module ConfigurationManager|Get-Command -Name New-CM') { return $node.Extent.Text }
            $node = $node.Parent
        }
        throw "No import block in $Path"
    }

    function script:Invoke-ImportBlock {
        param([string]$Block, [bool]$CmdletsLoaded)
        $shell = [powershell]::Create()
        try {
            [void]$shell.AddScript({
                    param($Block, $ModuleFile, $CmdletsLoaded)
                    $global:CmdletsLoaded = $CmdletsLoaded
                    $global:ImportCalls = 0
                    function global:Get-Module { }
                    function global:Get-Command {
                        [CmdletBinding()]
                        param([Parameter(Position = 0)]$Name)
                        if ($Name -eq 'Get-CMSite' -and $global:CmdletsLoaded) { 'loaded' }
                    }
                    # Answers as the console module does for a second saved connection of one site: an error of the
                    # import command, which ends the script only under the Stop preference.
                    function global:Import-Module {
                        [CmdletBinding()]
                        param([Parameter(Position = 0)]$Name, [switch]$Global)
                        $global:ImportCalls++
                        $fault = New-Object System.InvalidOperationException("A drive with the name 'ZZQ' already exists.")
                        $PSCmdlet.WriteError((New-Object System.Management.Automation.ErrorRecord($fault, 'DriveAlreadyExists', 'ResourceExists', $null)))
                    }
                    $ErrorActionPreference = 'Stop'
                    $modulePath = $ModuleFile
                    try { . ([scriptblock]::Create($Block)); $failure = '' }
                    catch { $failure = $_.Exception.Message }
                    [pscustomobject]@{ Failure = $failure; ImportCalls = $global:ImportCalls }
                }).AddArgument($Block).AddArgument($script:ModuleFile).AddArgument($CmdletsLoaded)
            return @($shell.Invoke())[0]
        }
        finally { $shell.Dispose() }
    }
}

AfterAll {
    $env:SMS_ADMIN_UI_PATH = $script:SavedAdminUi
}

Describe 'The scripts that import the console module' {
    It 'finds all of them' {
        $root = $PSScriptRoot
        @(Get-ChildItem -LiteralPath $root -Filter '*.ps1' -File -Recurse | Where-Object { $_.Name -notlike '*.Tests.ps1' -and (Get-Content -LiteralPath $_.FullName -Raw) -match 'Import-Module +(-Name +)?(\$(modulePath|strModulePath)|ConfigurationManager)' }).Count | Should -Be 34
    }

    It 'goes on in <Name> when the import reports a drive that exists already' -ForEach $script:Cases {
        $result = Invoke-ImportBlock -Block (Get-ImportBlock -Path $Path) -CmdletsLoaded $true
        $result.ImportCalls | Should -Be 1
        $result.Failure | Should -BeNullOrEmpty
    }

    It 'stops <Name> and names the import error when the import gives no cmdlets' -ForEach $script:Cases {
        $result = Invoke-ImportBlock -Block (Get-ImportBlock -Path $Path) -CmdletsLoaded $false
        $result.Failure | Should -Match 'did not load.*already exists'
    }
}
