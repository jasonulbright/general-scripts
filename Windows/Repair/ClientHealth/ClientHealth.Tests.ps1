#Requires -Version 5.1
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }
<#
    Pester 5 tests of ClientHealth.psm1. They use fake checks in TestDrive and run only
    on this computer: no WinRM, no AD and no change to Windows. Run them on a lab
    computer, not on the development PC (vault rule).

        Invoke-Pester -Path .\ClientHealth.Tests.ps1 -Output Detailed
#>

BeforeAll {
    $strModule = Join-Path -Path $PSScriptRoot -ChildPath 'ClientHealth.psm1'
    Import-Module -Name $strModule -Force

    # A fake Script check: returns the exit code and status of the -Code parameter.
    $script:strCheckDir = Join-Path -Path $TestDrive -ChildPath 'Checks'
    [void](New-Item -Path $script:strCheckDir -ItemType Directory -Force)
    $strFake = @'
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [string[]]$ComputerName,
    [pscredential]$Credential,
    [int]$ThrottleLimit = 32,
    [int]$Code = 0,
    [string]$ScriptStatus = 'Healthy',
    [switch]$DoRepair
)
$arrName = @($ComputerName)
if ($arrName.Count -eq 0) { $arrName = @($env:COMPUTERNAME) }
foreach ($strName in $arrName) {
    $intCode = $Code
    $strStatus = $ScriptStatus
    if ($DoRepair -and -not $WhatIfPreference) { $intCode = 0; $strStatus = 'Repaired' }
    if ($DoRepair -and $WhatIfPreference) { $intCode = 1; $strStatus = 'WhatIf' }
    [pscustomobject]@{ ComputerName = $strName; Status = $strStatus; ExitCode = $intCode; Message = "code $intCode"; LogPath = 'C:\fake.log' }
}
'@
    Set-Content -LiteralPath (Join-Path -Path $TestDrive -ChildPath 'Fake-Check.ps1') -Value $strFake -Encoding UTF8

    Set-Content -LiteralPath (Join-Path -Path $script:strCheckDir -ChildPath '10-Good.psd1') -Encoding UTF8 -Value @'
@{ Id = 'Good'; Name = 'Good check'; Kind = 'Script'; Script = '..\Fake-Check.ps1'; Default = $true
   CheckParameters = @{ Code = 0 }; RepairParameters = $null; ManualAction = 'Nothing.' }
'@
    Set-Content -LiteralPath (Join-Path -Path $script:strCheckDir -ChildPath '20-Bad.psd1') -Encoding UTF8 -Value @'
@{ Id = 'Bad'; Name = 'Bad check'; Kind = 'Script'; Script = '..\Fake-Check.ps1'; Default = $true
   CheckParameters = @{ Code = 1; ScriptStatus = 'Found' }; RepairParameters = @{ DoRepair = $true }
   RepairDescription = 'Fix the fake problem.' }
'@
    Set-Content -LiteralPath (Join-Path -Path $script:strCheckDir -ChildPath '30-OnDemand.psd1') -Encoding UTF8 -Value @'
@{ Id = 'OnDemand'; Name = 'On-demand action'; Kind = 'Script'; Script = '..\Fake-Check.ps1'; Default = $false; DetectsProblems = $false
   CheckParameters = @{ Code = 1 }; RepairParameters = @{ DoRepair = $true }; RepairDescription = 'Run the action.' }
'@
    Set-Content -LiteralPath (Join-Path -Path $script:strCheckDir -ChildPath '40-Missing.psd1') -Encoding UTF8 -Value @'
@{ Id = 'Missing'; Name = 'Missing script'; Kind = 'Script'; Script = '..\NotThere.ps1'; Default = $true
   CheckParameters = @{}; RepairParameters = $null }
'@
    Set-Content -LiteralPath (Join-Path -Path $script:strCheckDir -ChildPath '50-Block.check.ps1') -Encoding UTF8 -Value @'
@{ Id = 'Block'; Name = 'Script block check'; Kind = 'ScriptBlock'; Default = $true; RepairDescription = 'Block repair.'
   Settings = @{ Answer = 'Issue' }
   Test = { param([hashtable]$Settings) [pscustomobject]@{ Status = $Settings.Answer; Message = 'block test' } }
   Repair = { param([hashtable]$Settings) if ($Settings.WhatIf) { [pscustomobject]@{ Status = 'Issue'; Message = 'what if' } } else { [pscustomobject]@{ Status = 'Repaired'; Message = 'fixed' } } } }
'@
    # A drop-in script with no definition file: read for its parameters and help.
    Set-Content -LiteralPath (Join-Path -Path $script:strCheckDir -ChildPath '60-Test-DropIn.ps1') -Encoding UTF8 -Value @'
<#
.SYNOPSIS
    Drop-in test script.
#>
[CmdletBinding()]
param([string[]]$ComputerName, [pscredential]$Credential, [int]$ThrottleLimit = 32, [switch]$ReportOnly)
$arrName = @($ComputerName); if ($arrName.Count -eq 0) { $arrName = @($env:COMPUTERNAME) }
foreach ($strName in $arrName) {
    if ($ReportOnly) { [pscustomobject]@{ ComputerName = $strName; Status = 'Found'; ExitCode = 1; Message = 'found' } }
    else { [pscustomobject]@{ ComputerName = $strName; Status = 'Fixed'; ExitCode = 0; Message = 'fixed' } }
}
'@
    # A read-only drop-in script: never run when the folder is read.
    Set-Content -LiteralPath (Join-Path -Path $script:strCheckDir -ChildPath '70-Get-ReadOnly.ps1') -Encoding UTF8 -Value @'
param()
Set-Content -LiteralPath (Join-Path $env:TEMP 'clienthealth-ran.txt') -Value 'ran'
[pscustomobject]@{ ComputerName = $env:COMPUTERNAME; Status = 'Healthy'; ExitCode = 0; Message = 'ok' }
'@
}

AfterAll {
    Remove-Module -Name 'ClientHealth' -Force -ErrorAction SilentlyContinue
}

Describe 'Get-ClientHealthCheck' {
    It 'Reads the default checks and leaves out the on-demand check' {
        $arrCheck = @(Get-ClientHealthCheck -Path $script:strCheckDir)
        $arrCheck.Id | Should -Contain 'Good'
        $arrCheck.Id | Should -Contain 'Block'
        $arrCheck.Id | Should -Not -Contain 'OnDemand'
    }
    It 'Adds the on-demand check with -IncludeOnDemand and with -Id All' {
        @(Get-ClientHealthCheck -Path $script:strCheckDir -IncludeOnDemand).Id | Should -Contain 'OnDemand'
        @(Get-ClientHealthCheck -Path $script:strCheckDir -Id 'All').Id | Should -Contain 'OnDemand'
    }
    It 'Marks a check without a script as not available' {
        $objCheck = Get-ClientHealthCheck -Path $script:strCheckDir -Id 'Missing'
        $objCheck.Available | Should -BeFalse
    }
    It 'Sets CanRepair from RepairParameters and from the Repair block' {
        (Get-ClientHealthCheck -Path $script:strCheckDir -Id 'Good').CanRepair | Should -BeFalse
        (Get-ClientHealthCheck -Path $script:strCheckDir -Id 'Bad').CanRepair | Should -BeTrue
        (Get-ClientHealthCheck -Path $script:strCheckDir -Id 'Block').CanRepair | Should -BeTrue
    }
    It 'Makes a definition for a drop-in script without running it' {
        $strMarker = Join-Path -Path $env:TEMP -ChildPath 'clienthealth-ran.txt'
        Remove-Item -LiteralPath $strMarker -ErrorAction SilentlyContinue
        $objDrop = Get-ClientHealthCheck -Path $script:strCheckDir -Id 'Test-DropIn'
        $objDrop.Description | Should -Be 'Drop-in test script.'
        $objDrop.CanRepair | Should -BeTrue
        $objDrop.CheckParameters.ReportOnly | Should -BeTrue
        $objRead = Get-ClientHealthCheck -Path $script:strCheckDir -Id 'Get-ReadOnly'
        $objRead.CanRepair | Should -BeFalse
        $objRead.RemoteCapable | Should -BeFalse
        Test-Path -LiteralPath $strMarker | Should -BeFalse
    }
    It 'A drop-in script adds a column; removing it drops the column' {
        $arrCheck = @(Get-ClientHealthCheck -Path $script:strCheckDir -Id 'Good', 'Test-DropIn')
        $arrRow = @(Invoke-ClientHealthScan -Check $arrCheck)
        $objLine = @(ConvertTo-ClientHealthMatrix -Result $arrRow -Check $arrCheck)[0]
        $objLine.PSObject.Properties.Name | Should -Contain 'Test-DropIn'
        $objLine.'Test-DropIn' | Should -Be 'Issue'
        $objLine.Worst | Should -Be 'Issue'
        $arrOne = @(Get-ClientHealthCheck -Path $script:strCheckDir -Id 'Good')
        $objOne = @(ConvertTo-ClientHealthMatrix -Result @(Invoke-ClientHealthScan -Check $arrOne) -Check $arrOne)[0]
        $objOne.PSObject.Properties.Name | Should -Not -Contain 'Test-DropIn'
    }
    It 'Loads every definition in the real Checks folder' {
        $arrReal = @(Get-ClientHealthCheck -Id 'All' -WarningVariable arrWarn -WarningAction SilentlyContinue)
        $arrReal.Count | Should -BeGreaterOrEqual 15
        @($arrWarn).Count | Should -Be 0
        @($arrReal | Where-Object { -not $_.Available }).Count | Should -Be 0
        foreach ($strId in @('CcmCache', 'PolicyPlatform', 'MsvcRuntime', 'DiskSpace')) {
            $arrReal.Id | Should -Contain $strId
        }
        (Get-ClientHealthCheck -Id 'CcmCache').CanRepair | Should -BeTrue
        (Get-ClientHealthCheck -Id 'PolicyPlatform').CanRepair | Should -BeTrue
        (Get-ClientHealthCheck -Id 'MsvcRuntime').CanRepair | Should -BeFalse
        (Get-ClientHealthCheck -Id 'DiskSpace').CanRepair | Should -BeFalse
    }
}

Describe 'DiskSpace check' {
    BeforeAll {
        $script:objDisk = Get-ClientHealthCheck -Id 'DiskSpace'
    }
    It 'Defaults to 40 GB or 20 percent on the Windows drive, report only' {
        $script:objDisk.Settings.MinFreeGB | Should -Be 40
        $script:objDisk.Settings.MinFreePercent | Should -Be 20
        $script:objDisk.Settings.Drives | Should -Be 'System'
        $script:objDisk.CanRepair | Should -BeFalse
    }
    It 'Passes only when both limits are met' {
        $objRow = Invoke-ClientHealthScan -Check $script:objDisk -CheckParameter @{ DiskSpace = @{ MinFreeGB = 0.001; MinFreePercent = 0.001 } }
        $objRow.Status | Should -Be 'Healthy'
    }
    It 'Reports an issue when either limit is missed' {
        $objGB = Invoke-ClientHealthScan -Check $script:objDisk -CheckParameter @{ DiskSpace = @{ MinFreeGB = 1000000; MinFreePercent = 0.001 } }
        $objGB.Status | Should -Be 'Issue'
        $objPercent = Invoke-ClientHealthScan -Check $script:objDisk -CheckParameter @{ DiskSpace = @{ MinFreeGB = 0.001; MinFreePercent = 101 } }
        $objPercent.Status | Should -Be 'Issue'
    }
    It 'Turns a limit off with 0 and still applies the other' {
        $objGBOff = Invoke-ClientHealthScan -Check $script:objDisk -CheckParameter @{ DiskSpace = @{ MinFreeGB = 0; MinFreePercent = 0.001 } }
        $objGBOff.Status | Should -Be 'Healthy'
        $objGBOffLow = Invoke-ClientHealthScan -Check $script:objDisk -CheckParameter @{ DiskSpace = @{ MinFreeGB = 0; MinFreePercent = 101 } }
        $objGBOffLow.Status | Should -Be 'Issue'
        $objPercentOff = Invoke-ClientHealthScan -Check $script:objDisk -CheckParameter @{ DiskSpace = @{ MinFreeGB = 0.001; MinFreePercent = 0 } }
        $objPercentOff.Status | Should -Be 'Healthy'
        $objPercentOffLow = Invoke-ClientHealthScan -Check $script:objDisk -CheckParameter @{ DiskSpace = @{ MinFreeGB = 1000000; MinFreePercent = 0 } }
        $objPercentOffLow.Status | Should -Be 'Issue'
    }
    It 'Reports an issue when both limits are missed and names the drive' {
        $objRow = Invoke-ClientHealthScan -Check $script:objDisk -CheckParameter @{ DiskSpace = @{ MinFreeGB = 1000000; MinFreePercent = 101 } }
        $objRow.Status | Should -Be 'Issue'
        $objRow.Finding | Should -Match ([regex]::Escape($env:SystemDrive))
        $objRow.CanRepair | Should -BeFalse
    }
    It 'Checks every fixed drive with Drives = All' {
        $objRow = Invoke-ClientHealthScan -Check $script:objDisk -CheckParameter @{ DiskSpace = @{ Drives = 'All'; MinFreeGB = 0.001; MinFreePercent = 0.001 } }
        $objRow.Status | Should -Be 'Healthy'
        $objRow.Finding | Should -Match ([regex]::Escape($env:SystemDrive))
    }
    It 'Does not run when both limits are 0' {
        $objRow = Invoke-ClientHealthScan -Check $script:objDisk -CheckParameter @{ DiskSpace = @{ MinFreeGB = 0; MinFreePercent = 0 } }
        $objRow.Status | Should -Be 'NotRun'
    }
}

Describe 'Invoke-ClientHealthScan on this computer' {
    BeforeAll {
        $script:arrCheck = @(Get-ClientHealthCheck -Path $script:strCheckDir -Id 'All')
        $script:arrScan = @(Invoke-ClientHealthScan -Check $script:arrCheck)
    }
    It 'Returns one row for each check' {
        $script:arrScan.Count | Should -Be $script:arrCheck.Count
    }
    It 'Maps the exit codes to the row status' {
        ($script:arrScan | Where-Object CheckId -EQ 'Good').Status | Should -Be 'Healthy'
        ($script:arrScan | Where-Object CheckId -EQ 'Bad').Status | Should -Be 'Issue'
        ($script:arrScan | Where-Object CheckId -EQ 'OnDemand').Status | Should -Be 'Available'
        ($script:arrScan | Where-Object CheckId -EQ 'Missing').Status | Should -Be 'NotRun'
        ($script:arrScan | Where-Object CheckId -EQ 'Block').Status | Should -Be 'Issue'
    }
    It 'Gives a proposed fix only to rows that can be repaired' {
        $objBad = $script:arrScan | Where-Object CheckId -EQ 'Bad'
        $objBad.CanRepair | Should -BeTrue
        $objBad.ProposedFix | Should -Be 'Fix the fake problem.'
        ($script:arrScan | Where-Object CheckId -EQ 'Good').CanRepair | Should -BeFalse
    }
    It 'Marks the rows as local' {
        @($script:arrScan | Where-Object { -not $_.Local }).Count | Should -Be 0
    }
    It 'Applies -CheckParameter overrides' {
        $objCheck = Get-ClientHealthCheck -Path $script:strCheckDir -Id 'Good'
        $objRow = Invoke-ClientHealthScan -Check $objCheck -CheckParameter @{ Good = @{ Code = 3010 } }
        $objRow.Status | Should -Be 'RebootRequired'
    }
    It 'Stops before the next check when the state says Cancel' {
        $hashState = [hashtable]::Synchronized(@{ Cancel = $true; Step = '' })
        @(Invoke-ClientHealthScan -Check $script:arrCheck -State $hashState).Count | Should -Be 0
    }
}

Describe 'Invoke-ClientHealthRepair' {
    BeforeAll {
        $script:arrCheck = @(Get-ClientHealthCheck -Path $script:strCheckDir -Id 'All')
        $script:arrScan = @(Invoke-ClientHealthScan -Check $script:arrCheck)
    }
    It 'With -WhatIf returns WhatIf rows and does not repair' {
        $arrOut = @(Invoke-ClientHealthRepair -Result $script:arrScan -Check $script:arrCheck -WhatIf)
        $arrOut.CheckId | Sort-Object | Should -Be @('Bad', 'Block', 'OnDemand', 'Test-DropIn')
        @($arrOut.Mode | Select-Object -Unique) | Should -Be @('WhatIf')
        ($arrOut | Where-Object CheckId -EQ 'Bad').Status | Should -Be 'Issue'
        # The drop-in script has no -WhatIf: its dry run is the report run.
        ($arrOut | Where-Object CheckId -EQ 'Test-DropIn').Status | Should -Be 'Issue'
    }
    It 'Repairs the rows that can be repaired' {
        $arrOut = @(Invoke-ClientHealthRepair -Result $script:arrScan -Check $script:arrCheck -Confirm:$false)
        ($arrOut | Where-Object CheckId -EQ 'Bad').Status | Should -Be 'Repaired'
        ($arrOut | Where-Object CheckId -EQ 'Block').Status | Should -Be 'Repaired'
        ($arrOut | Where-Object CheckId -EQ 'Test-DropIn').Status | Should -Be 'Repaired'
        @($arrOut | Where-Object CheckId -EQ 'Good').Count | Should -Be 0
    }
    It 'Skips rows that cannot be repaired' {
        $arrGood = @($script:arrScan | Where-Object CheckId -EQ 'Good')
        @(Invoke-ClientHealthRepair -Result $arrGood -Check $script:arrCheck -Confirm:$false).Count | Should -Be 0
    }
}

Describe 'Resolve-ClientHealthTarget' {
    It 'Removes duplicates and keeps the FQDN' {
        $arrOut = @(Resolve-ClientHealthTarget -ComputerName 'PC01', 'pc01.contoso.com', 'PC02')
        $arrOut.Count | Should -Be 2
        $arrOut | Should -Contain 'pc01.contoso.com'
    }
    It 'Reads a text list with comments and a CSV list' {
        $strTxt = Join-Path -Path $TestDrive -ChildPath 'list.txt'
        Set-Content -LiteralPath $strTxt -Value @('# lab', 'CLIENT01', 'SRV01, SRV02', '') -Encoding UTF8
        @(Resolve-ClientHealthTarget -ListPath $strTxt).Count | Should -Be 3
        $strCsv = Join-Path -Path $TestDrive -ChildPath 'list.csv'
        Set-Content -LiteralPath $strCsv -Value @('Name,DNSHostName', 'CLIENT01,client01.contoso.com') -Encoding UTF8
        Resolve-ClientHealthTarget -ListPath $strCsv | Should -Be 'client01.contoso.com'
    }
    It 'Builds the in-chain group filter for the ADSI search' {
        Mock -ModuleName 'ClientHealth' -CommandName 'Get-Module' -MockWith { $null }
        Mock -ModuleName 'ClientHealth' -CommandName 'Get-ClientHealthAdDomainRoot' -MockWith { 'LDAP://DC=contoso,DC=com' }
        Mock -ModuleName 'ClientHealth' -CommandName 'Find-ClientHealthAdsi' -ParameterFilter { $Filter -like '*objectCategory=group*' } -MockWith {
            [pscustomobject]@{ Properties = @{ distinguishedname = @('CN=Pilot,OU=Groups,DC=contoso,DC=com') } }
        }
        Mock -ModuleName 'ClientHealth' -CommandName 'Get-ClientHealthAdRoot' -MockWith {
            $obj = [pscustomobject]@{ Properties = @{ primaryGroupToken = [pscustomobject]@{ Value = 1234 } } }
            $obj | Add-Member -MemberType ScriptMethod -Name 'RefreshCache' -Value { param($a) } -PassThru |
                Add-Member -MemberType ScriptMethod -Name 'Dispose' -Value { } -PassThru
        }
        Mock -ModuleName 'ClientHealth' -CommandName 'Find-ClientHealthAdsi' -ParameterFilter { $Filter -like '*objectCategory=computer*' } -MockWith {
            [pscustomobject]@{ Properties = @{ dnshostname = @('client01.contoso.com'); name = @('CLIENT01') } }
        }
        $arrOut = @(Get-ClientHealthAdComputer -Group 'Pilot' -Method 'Adsi')
        $arrOut | Should -Be @('client01.contoso.com')
        Should -Invoke -ModuleName 'ClientHealth' -CommandName 'Find-ClientHealthAdsi' -Times 1 -ParameterFilter {
            ($SearchRoot -eq 'LDAP://DC=contoso,DC=com') -and ($Filter -like '*memberOf:1.2.840.113556.1.4.1941:=CN=Pilot,OU=Groups,DC=contoso,DC=com*') -and ($Filter -like '*primaryGroupID=1234*') -and ($Filter -like '*userAccountControl:1.2.840.113556.1.4.803:=2*')
        }
    }
    It 'Searches an OU with the scope that it gets' {
        Mock -ModuleName 'ClientHealth' -CommandName 'Get-Module' -MockWith { $null }
        Mock -ModuleName 'ClientHealth' -CommandName 'Find-ClientHealthAdsi' -MockWith {
            [pscustomobject]@{ Properties = @{ dnshostname = @('pc9.contoso.com'); name = @('PC9') } }
        }
        Get-ClientHealthAdComputer -SearchBase 'OU=Workstations,DC=contoso,DC=com' -SearchScope 'OneLevel' -Method 'Adsi' | Should -Be 'pc9.contoso.com'
        Should -Invoke -ModuleName 'ClientHealth' -CommandName 'Find-ClientHealthAdsi' -Times 1 -ParameterFilter {
            ($Scope -eq 'OneLevel') -and ($SearchRoot -eq 'LDAP://OU=Workstations,DC=contoso,DC=com')
        }
    }
}

Describe 'Reports and exit codes' {
    It 'Picks the exit code with the highest severity' {
        $arrRow = @(
            [pscustomobject]@{ ExitCode = 0 },
            [pscustomobject]@{ ExitCode = 3010 },
            [pscustomobject]@{ ExitCode = 1 }
        )
        Get-ClientHealthExitCode -Result $arrRow | Should -Be 1
        Get-ClientHealthExitCode -Result @([pscustomobject]@{ ExitCode = 4 }, [pscustomobject]@{ ExitCode = 2 }) | Should -Be 2
        Get-ClientHealthExitCode -Result @() | Should -Be 0
    }
    It 'Writes CSV, HTML and JSON files and encodes HTML' {
        $objRow = New-ClientHealthResult -ComputerName 'PC<1>' -CheckId 'X' -CheckName 'X & Y' -Status 'Issue' -ExitCode 1 -Finding '<script>'
        $arrFile = @(Export-ClientHealthReport -Result $objRow -Path (Join-Path -Path $TestDrive -ChildPath 'out') -Format 'Csv', 'Html', 'Json')
        $arrFile.Count | Should -Be 4
        foreach ($strFile in $arrFile) { Test-Path -LiteralPath $strFile | Should -BeTrue }
        $strHtml = Get-Content -LiteralPath ($arrFile | Where-Object { $_ -like '*.html' }) -Raw
        $strHtml | Should -Not -Match '<script>'
        $strHtml | Should -Match '&lt;script&gt;'
        (Import-Csv -LiteralPath ($arrFile | Where-Object { $_ -like '*.csv' -and $_ -notlike '*-matrix.csv' })).ComputerName | Should -Be 'PC<1>'
    }
    It 'Writes the report in a -WhatIf scope' {
        $WhatIfPreference = $true
        $objRow = New-ClientHealthResult -ComputerName 'PC1' -CheckId 'X' -CheckName 'X' -Status 'Healthy' -ExitCode 0 -Finding 'ok'
        $arrFile = @(Export-ClientHealthReport -Result $objRow -Path (Join-Path -Path $TestDrive -ChildPath 'whatif') -Format 'Csv')
        Test-Path -LiteralPath $arrFile[0] | Should -BeTrue
    }
}
