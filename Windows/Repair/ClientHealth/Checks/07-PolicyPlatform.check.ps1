# Check definition of the ScriptBlock kind: Microsoft Policy Platform, which the
# ConfigMgr client installs for compliance settings (configuration baselines).
# A broken Policy Platform shows up as baselines that do not evaluate or report odd
# results. The common client health script only checks that the WMI namespace exists.
# This check also reads the classes in the namespace, the Windows Installer state of the
# product, its cached package, and the services and files that run from its folder.
@{
    Id = 'PolicyPlatform'
    Name = 'Microsoft Policy Platform'
    ColumnTitle = 'MPP'
    Description = 'Checks the Policy Platform that ConfigMgr compliance settings use: product registration and version, cached installer package, install folder, services, and the root\Microsoft\PolicyPlatform WMI namespace and its classes.'
    Kind = 'ScriptBlock'
    Default = $true
    DetectsProblems = $true
    # SampleClassCount: how many classes in the namespace are read to prove that the
    # namespace answers (0 = only list the classes).
    Settings = @{
        SampleClassCount = 5
    }
    RepairDescription = 'Repair the Policy Platform product with Windows Installer (cached package, or the copy in the ccmsetup folder), then compile ExtendedStatus.mof when the namespace was missing.'
    ManualAction = 'Repair or reinstall the ConfigMgr client, which installs the Policy Platform again.'

    Test = {
        param([hashtable]$Settings)
        $intSample = 5
        if ($Settings.ContainsKey('SampleClassCount')) { $intSample = [int]$Settings['SampleClassCount'] }

        $listFinding = New-Object -TypeName 'System.Collections.Generic.List[string]'
        $boolMsiFix = $false
        $boolMofFix = $false

        # Product in Add or Remove Programs.
        $objProduct = $null
        foreach ($strRoot in @('HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall')) {
            if (-not (Test-Path -LiteralPath $strRoot)) { continue }
            foreach ($objKey in @(Get-ChildItem -LiteralPath $strRoot -ErrorAction SilentlyContinue)) {
                $strName = [string]$objKey.GetValue('DisplayName')
                if ($strName -like 'Microsoft Policy Platform*') {
                    $objProduct = [pscustomobject]@{
                        Name = $strName
                        Version = [string]$objKey.GetValue('DisplayVersion')
                        ProductCode = $objKey.PSChildName
                        WindowsInstaller = ([string]$objKey.GetValue('WindowsInstaller') -eq '1')
                    }
                    break
                }
            }
            if ($null -ne $objProduct) { break }
        }
        $boolClient = $null -ne (Get-CimInstance -ClassName 'Win32_Service' -Filter "Name='CcmExec'" -ErrorAction SilentlyContinue)
        if (($null -eq $objProduct) -and -not $boolClient) {
            return [pscustomobject]@{
                Status = 'NotRun'
                Message = 'Neither the ConfigMgr client nor the Policy Platform is installed.'
                CanRepair = $false
            }
        }

        $strFolder = Join-Path -Path $env:ProgramFiles -ChildPath 'Microsoft Policy Platform'
        $strMsiState = ''
        $strMsiVersion = ''
        $strLocalPackage = ''
        $boolLocalPackage = $false
        if ($null -eq $objProduct) {
            $listFinding.Add('the ConfigMgr client is installed but the Policy Platform is not registered in Add or Remove Programs')
        } elseif ($objProduct.ProductCode -match '^\{[0-9A-Fa-f-]{36}\}$') {
            try {
                $objInstaller = New-Object -ComObject 'WindowsInstaller.Installer'
                $intState = [int]$objInstaller.ProductState($objProduct.ProductCode)
                $strMsiState = [string]$intState
                if ($intState -ne 5) {
                    $listFinding.Add(('Windows Installer reports product state {0} (5 = installed)' -f $intState))
                    $boolMsiFix = $true
                } else {
                    $strMsiVersion = [string]$objInstaller.ProductInfo($objProduct.ProductCode, 'VersionString')
                    $strLocalPackage = [string]$objInstaller.ProductInfo($objProduct.ProductCode, 'LocalPackage')
                    $strLocation = [string]$objInstaller.ProductInfo($objProduct.ProductCode, 'InstallLocation')
                    if (-not [string]::IsNullOrEmpty($strLocation)) { $strFolder = $strLocation.TrimEnd('\') }
                    $boolLocalPackage = (-not [string]::IsNullOrEmpty($strLocalPackage)) -and (Test-Path -LiteralPath $strLocalPackage -PathType Leaf)
                    if (-not $boolLocalPackage) {
                        $listFinding.Add('the cached installer package in C:\Windows\Installer is missing')
                        $boolMsiFix = $true
                    }
                    if ((-not [string]::IsNullOrEmpty($objProduct.Version)) -and ($objProduct.Version -ne $strMsiVersion)) {
                        $listFinding.Add(('Add or Remove Programs shows version {0}, Windows Installer {1}' -f $objProduct.Version, $strMsiVersion))
                        $boolMsiFix = $true
                    }
                }
            } catch {
                $listFinding.Add(('Windows Installer did not answer for the product: {0}' -f $_.Exception.Message))
            }
        }

        # Install folder, and services that run from it.
        $listService = New-Object -TypeName 'System.Collections.Generic.List[object]'
        if (-not (Test-Path -LiteralPath $strFolder -PathType Container)) {
            $listFinding.Add(('the folder {0} is missing' -f $strFolder))
            $boolMsiFix = $true
        } else {
            if (-not (Test-Path -LiteralPath (Join-Path -Path $strFolder -ChildPath 'ExtendedStatus.mof') -PathType Leaf)) {
                $listFinding.Add('ExtendedStatus.mof is missing from the Policy Platform folder')
                $boolMsiFix = $true
            }
            $strLike = ('*{0}*' -f (Split-Path -Path $strFolder -Leaf))
            foreach ($objSvc in @(Get-CimInstance -ClassName 'Win32_Service' -ErrorAction SilentlyContinue | Where-Object -FilterScript { [string]$_.PathName -like $strLike })) {
                $strPath = ([string]$objSvc.PathName).Trim()
                if ($strPath.StartsWith('"')) {
                    $strPath = $strPath.Substring(1, $strPath.IndexOf('"', 1) - 1)
                } elseif ($strPath -match '^(.+?\.exe)') {
                    $strPath = $Matches[1]
                }
                $boolBinary = Test-Path -LiteralPath $strPath -PathType Leaf
                $listService.Add([pscustomobject]@{
                        Name = [string]$objSvc.Name
                        State = [string]$objSvc.State
                        StartMode = [string]$objSvc.StartMode
                        Binary = $strPath
                        BinaryFound = $boolBinary
                    })
                if (-not $boolBinary) {
                    $listFinding.Add(('the program of service {0} is missing ({1})' -f $objSvc.Name, $strPath))
                    $boolMsiFix = $true
                }
                if ([string]$objSvc.StartMode -eq 'Disabled') {
                    $listFinding.Add(('service {0} is disabled' -f $objSvc.Name))
                    $boolMsiFix = $true
                }
            }
            if (($null -ne $objProduct) -and ($listService.Count -eq 0)) {
                $listFinding.Add('no service runs from the Policy Platform folder')
                $boolMsiFix = $true
            }
        }

        # WMI namespace and classes.
        $intClass = 0
        $listSubNamespace = New-Object -TypeName 'System.Collections.Generic.List[string]'
        $listClassError = New-Object -TypeName 'System.Collections.Generic.List[string]'
        $intSampled = 0
        $strClassNames = ''
        $objNamespace = Get-CimInstance -Namespace 'root\Microsoft' -ClassName '__NAMESPACE' -Filter "Name='PolicyPlatform'" -ErrorAction SilentlyContinue
        if ($null -eq $objNamespace) {
            $listFinding.Add('the WMI namespace root\Microsoft\PolicyPlatform is missing')
            $boolMofFix = $true
        } else {
            foreach ($objSub in @(Get-CimInstance -Namespace 'root\Microsoft\PolicyPlatform' -ClassName '__NAMESPACE' -ErrorAction SilentlyContinue)) {
                $listSubNamespace.Add([string]$objSub.Name)
            }
            try {
                $arrClass = @(Get-CimClass -Namespace 'root\Microsoft\PolicyPlatform' -ErrorAction Stop | Where-Object -FilterScript { -not $_.CimClassName.StartsWith('__') })
                $intClass = $arrClass.Count
                $strClassNames = (@($arrClass | Select-Object -First 25 | ForEach-Object -Process { $_.CimClassName }) -join ', ')
                # Read classes that a provider fills (qualifier "dynamic") first: they show
                # whether the provider behind the namespace answers.
                $arrSample = @($arrClass | Where-Object -FilterScript { $null -ne ($_.CimClassQualifiers | Where-Object -FilterScript { $_.Name -eq 'dynamic' }) })
                if ($arrSample.Count -eq 0) { $arrSample = $arrClass }
                if ($intClass -eq 0) {
                    $listFinding.Add('the namespace root\Microsoft\PolicyPlatform has no classes')
                    $boolMofFix = $true
                }
                foreach ($objClass in @($arrSample | Select-Object -First $intSample)) {
                    $intSampled++
                    try {
                        $null = Get-CimInstance -Namespace 'root\Microsoft\PolicyPlatform' -ClassName $objClass.CimClassName -ErrorAction Stop | Select-Object -First 1
                    } catch {
                        if ($_.Exception.Message -notmatch 'not supported') {
                            $listClassError.Add(('{0}: {1}' -f $objClass.CimClassName, $_.Exception.Message))
                        }
                    }
                }
                if (($intSampled -gt 0) -and ($listClassError.Count -eq $intSampled)) {
                    $listFinding.Add(('none of the {0} classes read in root\Microsoft\PolicyPlatform answered' -f $intSampled))
                    $boolMofFix = $true
                    $boolMsiFix = $true
                } elseif ($listClassError.Count -gt 0) {
                    $listFinding.Add(('{0} of {1} classes read in root\Microsoft\PolicyPlatform failed' -f $listClassError.Count, $intSampled))
                }
            } catch {
                $listFinding.Add(('the classes of root\Microsoft\PolicyPlatform could not be listed: {0}' -f $_.Exception.Message))
                $boolMofFix = $true
            }
        }

        # Is a repair source there?
        $strCcmSetupMsi = Join-Path -Path $env:windir -ChildPath 'ccmsetup\MicrosoftPolicyPlatformSetup.msi'
        $boolSource = $boolLocalPackage -or (Test-Path -LiteralPath $strCcmSetupMsi -PathType Leaf)
        $boolMof = Test-Path -LiteralPath (Join-Path -Path $strFolder -ChildPath 'ExtendedStatus.mof') -PathType Leaf
        $boolCanRepair = ($boolMsiFix -and $boolSource -and ($null -ne $objProduct)) -or ($boolMofFix -and ($boolMof -or $boolSource))

        $strVersion = ''
        if ($null -ne $objProduct) { $strVersion = $objProduct.Version }
        $strSummary = ('Policy Platform {0}, {1} classes in root\Microsoft\PolicyPlatform, {2} services.' -f $strVersion, $intClass, $listService.Count)
        $strStatus = 'Healthy'
        $strMessage = $strSummary
        if ($listFinding.Count -gt 0) {
            $strStatus = 'Issue'
            $strMessage = ('{0} Found: {1}.' -f $strSummary, ($listFinding -join '; '))
            if (-not $boolCanRepair) {
                $strMessage = ('{0} No repair source on the computer.' -f $strMessage)
            }
        }
        $strProductCode = ''
        if ($null -ne $objProduct) { $strProductCode = $objProduct.ProductCode }
        [pscustomobject]@{
            Status = $strStatus
            Message = $strMessage
            CanRepair = (($listFinding.Count -gt 0) -and $boolCanRepair)
            ProductCode = $strProductCode
            ArpVersion = $strVersion
            MsiVersion = $strMsiVersion
            MsiState = $strMsiState
            LocalPackage = $strLocalPackage
            Folder = $strFolder
            ClassCount = $intClass
            ClassNames = $strClassNames
            SubNamespaces = ($listSubNamespace -join ', ')
            ClassErrors = $listClassError.ToArray()
            Services = $listService.ToArray()
            Findings = $listFinding.ToArray()
        }
    }

    Repair = {
        param([hashtable]$Settings)
        $strLogFolder = Join-Path -Path $env:windir -ChildPath 'Logs\WindowsRepair'
        $strFolder = Join-Path -Path $env:ProgramFiles -ChildPath 'Microsoft Policy Platform'
        $strCode = ''
        foreach ($strRoot in @('HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall')) {
            if (-not (Test-Path -LiteralPath $strRoot)) { continue }
            foreach ($objKey in @(Get-ChildItem -LiteralPath $strRoot -ErrorAction SilentlyContinue)) {
                if (([string]$objKey.GetValue('DisplayName') -like 'Microsoft Policy Platform*') -and ($objKey.PSChildName -match '^\{[0-9A-Fa-f-]{36}\}$')) {
                    $strCode = $objKey.PSChildName
                    break
                }
            }
            if (-not [string]::IsNullOrEmpty($strCode)) { break }
        }

        # Pick the repair source: the cached package, else the ccmsetup copy when its
        # ProductCode is the installed one.
        $strSource = ''
        $strCcmSetupMsi = Join-Path -Path $env:windir -ChildPath 'ccmsetup\MicrosoftPolicyPlatformSetup.msi'
        if (-not [string]::IsNullOrEmpty($strCode)) {
            try {
                $objInstaller = New-Object -ComObject 'WindowsInstaller.Installer'
                $strLocal = ''
                try { $strLocal = [string]$objInstaller.ProductInfo($strCode, 'LocalPackage') } catch { $strLocal = '' }
                $strLocation = ''
                try { $strLocation = [string]$objInstaller.ProductInfo($strCode, 'InstallLocation') } catch { $strLocation = '' }
                if (-not [string]::IsNullOrEmpty($strLocation)) { $strFolder = $strLocation.TrimEnd('\') }
                if ((-not [string]::IsNullOrEmpty($strLocal)) -and (Test-Path -LiteralPath $strLocal -PathType Leaf)) {
                    $strSource = $strCode
                } elseif (Test-Path -LiteralPath $strCcmSetupMsi -PathType Leaf) {
                    $objDb = $objInstaller.OpenDatabase($strCcmSetupMsi, 0)
                    $objView = $objDb.OpenView("SELECT Value FROM Property WHERE Property='ProductCode'")
                    $objView.Execute()
                    $objRecord = $objView.Fetch()
                    $strMsiCode = ''
                    if ($null -ne $objRecord) { $strMsiCode = [string]$objRecord.StringData(1) }
                    $objView.Close()
                    if ($strMsiCode -eq $strCode) { $strSource = $strCcmSetupMsi }
                }
            } catch {
                $strSource = ''
            }
        }

        $objNamespace = Get-CimInstance -Namespace 'root\Microsoft' -ClassName '__NAMESPACE' -Filter "Name='PolicyPlatform'" -ErrorAction SilentlyContinue
        $strMof = Join-Path -Path $strFolder -ChildPath 'ExtendedStatus.mof'
        $listPlan = New-Object -TypeName 'System.Collections.Generic.List[string]'
        if (-not [string]::IsNullOrEmpty($strSource)) {
            $listPlan.Add(('repair the product with Windows Installer from {0}' -f $(if ($strSource -eq $strCode) { 'the cached package' } else { $strSource })))
        }
        if (($null -eq $objNamespace) -or [string]::IsNullOrEmpty($strSource)) {
            $listPlan.Add(('compile {0}' -f $strMof))
        }
        if ([string]::IsNullOrEmpty($strSource) -and -not (Test-Path -LiteralPath $strMof -PathType Leaf)) {
            return [pscustomobject]@{
                Status = 'NotRun'
                Message = 'No repair source: no cached package, no matching MicrosoftPolicyPlatformSetup.msi in ccmsetup, no ExtendedStatus.mof. Repair or reinstall the ConfigMgr client.'
            }
        }
        if ($Settings.WhatIf) {
            return [pscustomobject]@{
                Status = 'Issue'
                Message = ('What if: {0}.' -f ($listPlan -join ', then '))
            }
        }

        $listDone = New-Object -TypeName 'System.Collections.Generic.List[string]'
        $intMsiCode = 0
        if (-not [string]::IsNullOrEmpty($strSource)) {
            if (-not (Test-Path -LiteralPath $strLogFolder)) { $null = New-Item -Path $strLogFolder -ItemType Directory -Force }
            $strLog = Join-Path -Path $strLogFolder -ChildPath ('PolicyPlatformRepair_{0}.log' -f (Get-Date -Format 'yyyyMMdd_HHmmss'))
            # The v option recaches the package from the original source and fails with 1612
            # when that source is gone, so it is only used with the ccmsetup copy.
            $strOption = '/fvomus'
            if ($strSource -eq $strCode) { $strOption = '/fomus' }
            $objProcess = Start-Process -FilePath (Join-Path -Path $env:windir -ChildPath 'System32\msiexec.exe') -ArgumentList @($strOption, ('"{0}"' -f $strSource), '/qn', '/norestart', '/l*v', ('"{0}"' -f $strLog)) -Wait -PassThru -WindowStyle Hidden
            $intMsiCode = [int]$objProcess.ExitCode
            $listDone.Add(('msiexec repair exit code {0} (log {1})' -f $intMsiCode, $strLog))
            if ((@(0, 1641, 3010) -notcontains $intMsiCode) -and ($null -ne $objNamespace)) {
                return [pscustomobject]@{
                    Status = 'RepairFailed'
                    Message = ('The Windows Installer repair failed: {0}.' -f ($listDone -join '; '))
                }
            }
        }
        # $objNamespace is still the state before the repair.
        if (($null -eq $objNamespace) -and (Test-Path -LiteralPath $strMof -PathType Leaf)) {
            $strOutput = & (Join-Path -Path $env:windir -ChildPath 'System32\wbem\mofcomp.exe') $strMof 2>&1 | Out-String
            $listDone.Add(('mofcomp exit code {0}' -f $LASTEXITCODE))
            if ($LASTEXITCODE -ne 0) {
                return [pscustomobject]@{
                    Status = 'RepairFailed'
                    Message = ('{0}. mofcomp output: {1}' -f ($listDone -join '; '), $strOutput.Trim())
                }
            }
            # The ConfigMgr client adds its own classes to the namespace from this file.
            $strClientMof = Join-Path -Path $env:windir -ChildPath 'CCM\DiscoveryStatus.mof'
            if (Test-Path -LiteralPath $strClientMof -PathType Leaf) {
                $strOutput = & (Join-Path -Path $env:windir -ChildPath 'System32\wbem\mofcomp.exe') $strClientMof 2>&1 | Out-String
                $listDone.Add(('mofcomp of the ConfigMgr client classes exit code {0}' -f $LASTEXITCODE))
            }
        }
        $objNamespace = Get-CimInstance -Namespace 'root\Microsoft' -ClassName '__NAMESPACE' -Filter "Name='PolicyPlatform'" -ErrorAction SilentlyContinue
        if (($null -eq $objNamespace) -or (@(0, 1641, 3010) -notcontains $intMsiCode)) {
            return [pscustomobject]@{
                Status = 'RepairFailed'
                Message = ('{0}.' -f ($listDone -join '; '))
            }
        }
        $strStatus = 'Repaired'
        if (@(1641, 3010) -contains $intMsiCode) { $strStatus = 'RebootRequired' }
        [pscustomobject]@{
            Status = $strStatus
            Message = ('{0}. The namespace answers.' -f ($listDone -join '; '))
        }
    }
}
