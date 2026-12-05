#Requires -Modules Pester
# The drive step of the ConfigMgr scripts. The console can save one site code for two servers, so a drive of the site
# code can name a server other than the one the script was started with. The function runs here with stand-ins for the
# drive and location commands. No ConfigMgr module is loaded and no site drive is opened.

BeforeDiscovery {
    $script:Root = $PSScriptRoot
    $script:Cases = @(Get-ChildItem -LiteralPath $script:Root -Filter '*.ps1' -File -Recurse |
            Where-Object { $_.Name -notlike '*.Tests.ps1' -and (Get-Content -LiteralPath $_.FullName -Raw) -match 'PSProvider CMSite' } |
            ForEach-Object { @{ Path = $_.FullName; Name = $_.Name } })
}

BeforeAll {
    $script:Root = $PSScriptRoot

    function script:Get-ScriptAst {
        param([string]$Path)
        [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$null, [ref]$null)
    }

    function script:Get-DriveStep {
        param([string]$Path)
        @((Get-ScriptAst -Path $Path).FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Enter-CMSiteDrive' }, $true))
    }

    function script:Get-NormalText {
        param([string]$Text)
        (($Text -split '\r?\n') | ForEach-Object { $_.Trim() }) -join "`n"
    }

    $reference = @(Get-ChildItem -LiteralPath $script:Root -Filter 'remove-allapps.ps1' -File -Recurse)[0]
    $script:Reference = (Get-DriveStep -Path $reference.FullName)[0].Extent.Text

    function script:Invoke-DriveStep {
        param([string]$DriveRoot, [string]$Server, [string]$Current = 'C', [switch]$NewFails, [switch]$NoSite)
        $shell = [powershell]::Create()
        try {
            [void]$shell.AddScript({
                    param($Function, $DriveRoot, $Server, $Current, $NewFails, $NoSite)
                    $global:Calls = New-Object System.Collections.Generic.List[string]
                    $global:Drive = if ($DriveRoot) { [pscustomobject]@{ Name = 'ZZQ'; Root = $DriveRoot } }
                    $global:Current = $Current
                    $global:NewFails = $NewFails
                    $global:NoSite = $NoSite
                    function global:Get-PSDrive { [CmdletBinding()] param($Name, $PSProvider) $global:Drive }
                    function global:Remove-PSDrive {
                        [CmdletBinding(SupportsShouldProcess)] param($Name, [switch]$Force)
                        $global:Calls.Add("remove $($global:Drive.Root)"); $global:Drive = $null
                    }
                    function global:New-PSDrive {
                        [CmdletBinding(SupportsShouldProcess)] param($Name, $PSProvider, $Root, $Scope)
                        if ($global:NewFails) { throw 'The server does not answer.' }
                        $global:Calls.Add("new $Root $Scope"); $global:Drive = [pscustomobject]@{ Name = $Name; Root = $Root }
                    }
                    function global:Set-Location { [CmdletBinding()] param([Parameter(Position = 0)]$Path) $global:Calls.Add("go $Path") }
                    function global:Get-Location { [pscustomobject]@{ Drive = [pscustomobject]@{ Name = $global:Current }; Path = "$($global:Current):\start" } }
                    function global:Get-CMSite { [CmdletBinding()] param($SiteCode) if (-not $global:NoSite) { $SiteCode } }
                    function global:Write-Host { param([Parameter(Position = 0)]$Object) $global:Calls.Add("say $Object") }
                    $ErrorActionPreference = 'Continue'
                    . ([scriptblock]::Create($Function))
                    try { Enter-CMSiteDrive -SiteCode 'ZZQ' -Server $Server; $failure = '' }
                    catch { $failure = $_.Exception.Message }
                    [pscustomobject]@{ Failure = $failure; Calls = @($global:Calls) }
                }).AddArgument($script:Reference).AddArgument($DriveRoot).AddArgument($Server).AddArgument($Current).AddArgument([bool]$NewFails).AddArgument([bool]$NoSite)
            return @($shell.Invoke())[0]
        }
        finally { $shell.Dispose() }
    }
}

Describe 'The drive step' {
    It 'makes the drive for the server when there is none' {
        $r = Invoke-DriveStep -Server 'newcm'
        $r.Failure | Should -BeNullOrEmpty
        $r.Calls | Should -Be @('new newcm Global', 'go ZZQ:\', 'say Site ZZQ on newcm.')
    }

    It 'keeps a drive that names the server' {
        $r = Invoke-DriveStep -DriveRoot 'NEWCM.contoso.com' -Server 'newcm.CONTOSO.com.'
        $r.Failure | Should -BeNullOrEmpty
        @($r.Calls -match '^(new|remove) ') | Should -BeNullOrEmpty
    }

    It 'replaces the drive <Root> when the script was started for <Server>' -ForEach @(
        @{ Root = 'oldcm'; Server = 'newcm' }
        @{ Root = 'newcm'; Server = 'newcm.contoso.com' }
        @{ Root = 'newcm.contoso.com'; Server = 'newcm' }
        @{ Root = 'newcm.fabrikam.com'; Server = 'newcm.contoso.com' }
    ) {
        $r = Invoke-DriveStep -DriveRoot $Root -Server $Server
        $r.Failure | Should -BeNullOrEmpty
        $r.Calls[0] | Should -Be "remove $Root"
        $r.Calls[1] | Should -Be "new $Server Global"
        $r.Calls[-1] | Should -Be "say Site ZZQ on $Server."
    }

    It 'leaves the drive before it removes it' {
        $r = Invoke-DriveStep -DriveRoot 'oldcm' -Server 'newcm' -Current 'ZZQ'
        $r.Calls[0] | Should -Be "go $env:SystemRoot"
        $r.Calls[1] | Should -Be 'remove oldcm'
    }

    It 'stops when the server cannot be reached, and does not keep the other drive' {
        $r = Invoke-DriveStep -DriveRoot 'oldcm' -Server 'newcm' -NewFails
        $r.Failure | Should -BeLike 'Cannot use site ZZQ on newcm. Nothing was changed.*does not answer*'
        $r.Calls | Should -Be @('remove oldcm', 'go C:\start')
    }

    It 'stops and goes back when the server returns no site' {
        $r = Invoke-DriveStep -Server 'newcm' -NoSite
        $r.Failure | Should -BeLike 'Cannot use site ZZQ on newcm. Nothing was changed.*'
        $r.Calls[-1] | Should -Be 'go C:\start'
    }
}

Describe 'The scripts that open a site drive' {
    It 'finds all of them' {
        @(Get-ChildItem -LiteralPath $script:Root -Filter '*.ps1' -File -Recurse | Where-Object { $_.Name -notlike '*.Tests.ps1' -and (Get-Content -LiteralPath $_.FullName -Raw) -match 'PSProvider CMSite' }).Count | Should -Be 34
    }

    It '<Name> has the same drive step and calls it with its server' -ForEach $script:Cases {
        $steps = @(Get-DriveStep -Path $Path)
        $steps.Count | Should -Be 1
        Get-NormalText -Text $steps[0].Extent.Text | Should -BeExactly (Get-NormalText -Text $script:Reference)
        $ast = Get-ScriptAst -Path $Path
        $calls = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Enter-CMSiteDrive' }, $true))
        $calls.Count | Should -Be 1
        $calls[0].Extent.Text | Should -Match '-Server \$(SiteServer|SMSProvider|Server)$'
        $step = $steps[0].Extent
        $outside = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -in 'New-PSDrive', 'Remove-PSDrive' }, $true) |
                Where-Object { $_.Extent.StartOffset -lt $step.StartOffset -or $_.Extent.EndOffset -gt $step.EndOffset })
        $outside | Should -BeNullOrEmpty
    }

    It '<Name> runs no site command before the drive step' -ForEach @($script:Cases | Where-Object { $_.Name -ne 'New-SpecExecApplications.ps1' }) {
        $ast = Get-ScriptAst -Path $Path
        $call = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Enter-CMSiteDrive' }, $true))[0]
        $early = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -match '^[A-Za-z]+-CM[A-Z]' }, $true) | Where-Object {
                $parent = $_.Parent
                while ($parent -and $parent -isnot [System.Management.Automation.Language.FunctionDefinitionAst]) { $parent = $parent.Parent }
                -not $parent -and $_.Extent.StartOffset -lt $call.Extent.StartOffset
            })
        $early | Should -BeNullOrEmpty
    }

    It 'names the server in every confirmation of <Name>' -ForEach @($script:Cases | Where-Object { (Get-Content -LiteralPath $_.Path -Raw) -match 'Read-Host "|-Prompt "|ShouldProcess\(' }) {
        $questions = @(Get-Content -LiteralPath $Path | Where-Object { $_ -match 'Read-Host "Type YES|Read-Host "Remove|-Prompt ".*\[Y\]es.*Create|-Prompt "\s*Create|ShouldProcess\(' })
        foreach ($question in $questions) { $question | Should -Match '\$\{?(SiteServer|SMSProvider)' }
    }
}
