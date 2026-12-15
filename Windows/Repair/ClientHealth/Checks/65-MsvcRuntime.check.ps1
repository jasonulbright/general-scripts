# Check definition of the ScriptBlock kind: Microsoft Visual C++ runtimes.
# A damaged runtime shows up as other products that fail to install, update or start.
# This check compares three views of each runtime family (major version) and
# architecture:
#   - Add or Remove Programs: the bundle entries and the MSI entries (Minimum Runtime,
#     Additional Runtime) with their versions;
#   - Windows Installer: product state, version and cached package of each MSI entry;
#   - the runtime DLLs in System32 and SysWOW64 and their file versions.
# Families 10 (2010), 11 (2012), 12 (2013) and 14 (2015-2022) upgrade in place, so one
# architecture should carry one version. More than one version in such a family (for
# example 9 entries from 7 different 14.x versions) is reported. Families 8 (2005) and
# 9 (2008) install side by side, so several versions there are normal and only listed.
# The check reports only. A fix needs a judgment per computer (which registration is
# stale, which installer to run), so it has no automatic repair.
@{
    Id = 'MsvcRuntime'
    Name = 'Visual C++ runtimes'
    ColumnTitle = 'MSVC Runtimes'
    Description = 'Finds Visual C++ runtime corruption: several versions inside one major version, Add or Remove Programs and Windows Installer versions that differ, broken MSI registrations, missing cached packages, and runtime DLLs that are missing or have another version than the registered runtime.'
    Kind = 'ScriptBlock'
    Default = $true
    DetectsProblems = $true
    # IncludeDebug: also count the Visual Studio debug runtimes in the version rule.
    # CheckFiles: compare the DLLs in System32 and SysWOW64 with the registered version.
    Settings = @{
        IncludeDebug = $false
        CheckFiles = $true
    }
    ManualAction = 'Remove the stale registrations (Windows\Registry\Remove-AppRegistryEntries.ps1 with -DisplayName ''*Visual C++*'' and the old -DisplayVersion), repair a broken MSI registration with the MSI repair kit, then install the current redistributable for each architecture.'

    Test = {
        param([hashtable]$Settings)
        $boolIncludeDebug = $false
        $boolCheckFiles = $true
        if ($Settings.ContainsKey('IncludeDebug')) { $boolIncludeDebug = [bool]$Settings['IncludeDebug'] }
        if ($Settings.ContainsKey('CheckFiles')) { $boolCheckFiles = [bool]$Settings['CheckFiles'] }

        # Version text to a comparable [version]. Families 8 and 9 keep four parts
        # (side-by-side builds differ in the fourth); later families use three.
        $sbVersion = {
            param([string]$Text)
            if ($Text -notmatch '(\d+)\.(\d+)\.(\d+)(?:\.(\d+))?') { return $null }
            $intMajor = [int]$Matches[1]
            $intRevision = 0
            if (($intMajor -le 9) -and -not [string]::IsNullOrEmpty($Matches[4])) { $intRevision = [int]$Matches[4] }
            New-Object -TypeName 'System.Version' -ArgumentList $intMajor, ([int]$Matches[2]), ([int]$Matches[3]), $intRevision
        }
        $sbText = {
            param([version]$Version)
            if ($Version.Major -le 9) { return $Version.ToString(4) }
            $Version.ToString(3)
        }

        $objInstaller = $null
        try { $objInstaller = New-Object -ComObject 'WindowsInstaller.Installer' } catch { $objInstaller = $null }

        # 1. Add or Remove Programs entries.
        $listEntry = New-Object -TypeName 'System.Collections.Generic.List[object]'
        foreach ($strRoot in @('HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall')) {
            if (-not (Test-Path -LiteralPath $strRoot)) { continue }
            foreach ($objKey in @(Get-ChildItem -LiteralPath $strRoot -ErrorAction SilentlyContinue)) {
                $strName = [string]$objKey.GetValue('DisplayName')
                if ($strName -notmatch 'Microsoft Visual C\+\+') { continue }
                if ($strName -match 'Compilers|Build Tools') { continue }
                $strVersionText = [string]$objKey.GetValue('DisplayVersion')
                $objVersion = & $sbVersion $strVersionText
                if ($null -eq $objVersion) { $objVersion = & $sbVersion $strName }
                if ($null -eq $objVersion) { continue }
                $strArch = 'unknown'
                if ($strName -match '(?i)\bARM64\b') { $strArch = 'arm64' }
                elseif ($strName -match '(?i)\b(x64|amd64)\b') { $strArch = 'x64' }
                elseif ($strName -match '(?i)\b(x86)\b') { $strArch = 'x86' }
                elseif ($strRoot -like '*WOW6432Node*') { $strArch = 'x86' }
                $strKind = 'Other'
                if ($strName -match '(?i)Debug Runtime') { $strKind = 'Debug' }
                elseif ($null -ne $objKey.GetValue('BundleCachePath') -or $null -ne $objKey.GetValue('BundleUpgradeCode') -or $null -ne $objKey.GetValue('BundleProviderKey')) { $strKind = 'Bundle' }
                elseif ([string]$objKey.GetValue('WindowsInstaller') -eq '1') { $strKind = 'Msi' }

                $strState = ''
                $strMsiVersion = ''
                $strCached = ''
                # A bundle key is a GUID too, but it is not a Windows Installer product.
                if (($strKind -ne 'Bundle') -and ($objKey.PSChildName -match '^\{[0-9A-Fa-f-]{36}\}$') -and ($null -ne $objInstaller)) {
                    try {
                        $intState = [int]$objInstaller.ProductState($objKey.PSChildName)
                        $strState = [string]$intState
                        if ($intState -eq 5) {
                            $strMsiVersion = [string]$objInstaller.ProductInfo($objKey.PSChildName, 'VersionString')
                            $strLocal = [string]$objInstaller.ProductInfo($objKey.PSChildName, 'LocalPackage')
                            if ([string]::IsNullOrEmpty($strLocal)) { $strCached = 'none' }
                            elseif (Test-Path -LiteralPath $strLocal -PathType Leaf) { $strCached = 'ok' }
                            else { $strCached = 'missing' }
                        }
                    } catch {
                        $strState = 'error'
                    }
                }
                $listEntry.Add([pscustomobject]@{
                        Name = $strName
                        Key = $objKey.PSChildName
                        Version = $objVersion
                        Family = $objVersion.Major
                        Arch = $strArch
                        Kind = $strKind
                        MsiState = $strState
                        MsiVersion = $strMsiVersion
                        Cached = $strCached
                    })
            }
        }

        # 2. Runtime DLLs for each family. Core files must be there when the family is
        # registered; the others are compared only when they exist (older builds lack them).
        $hashCore = @{
            14 = @('vcruntime140.dll', 'msvcp140.dll', 'concrt140.dll', 'vccorlib140.dll')
            12 = @('msvcr120.dll', 'msvcp120.dll')
            11 = @('msvcr110.dll', 'msvcp110.dll')
            10 = @('msvcr100.dll', 'msvcp100.dll')
        }
        $hashExtra = @{
            14 = @('msvcp140_1.dll', 'msvcp140_2.dll', 'vcruntime140_1.dll', 'msvcp140_atomic_wait.dll', 'msvcp140_codecvt_ids.dll')
        }
        $strOsArch = [string]$env:PROCESSOR_ARCHITEW6432
        if ([string]::IsNullOrEmpty($strOsArch)) { $strOsArch = [string]$env:PROCESSOR_ARCHITECTURE }
        $strSystem = Join-Path -Path $env:windir -ChildPath 'System32'
        if (-not [string]::IsNullOrEmpty([string]$env:PROCESSOR_ARCHITEW6432)) {
            # A 32-bit PowerShell sees SysWOW64 as System32.
            $strSystem = Join-Path -Path $env:windir -ChildPath 'Sysnative'
        }
        $hashFolder = @{}
        switch ($strOsArch.ToUpperInvariant()) {
            'AMD64' { $hashFolder['x64'] = $strSystem; $hashFolder['x86'] = (Join-Path -Path $env:windir -ChildPath 'SysWOW64') }
            'ARM64' { $hashFolder['arm64'] = $strSystem; $hashFolder['x86'] = (Join-Path -Path $env:windir -ChildPath 'SysWOW64') }
            default { $hashFolder['x86'] = $strSystem }
        }

        # 3. Compare, per family and architecture.
        $listFinding = New-Object -TypeName 'System.Collections.Generic.List[string]'
        $listGroup = New-Object -TypeName 'System.Collections.Generic.List[object]'
        $listSummary = New-Object -TypeName 'System.Collections.Generic.List[string]'
        foreach ($objGroup in @($listEntry | Group-Object -Property 'Family', 'Arch' | Sort-Object -Property 'Name')) {
            $intFamily = [int]$objGroup.Group[0].Family
            $strArch = [string]$objGroup.Group[0].Arch
            $strLabel = ('{0}.x {1}' -f $intFamily, $strArch)
            $arrRuntime = @($objGroup.Group | Where-Object -FilterScript { $boolIncludeDebug -or ($_.Kind -ne 'Debug') })
            $arrVersion = @($arrRuntime | ForEach-Object -Process { $_.Version } | Sort-Object -Unique)
            $arrVersionText = @($arrVersion | ForEach-Object -Process { & $sbText $_ })
            $objNewest = $null
            if ($arrVersion.Count -gt 0) { $objNewest = $arrVersion[-1] }

            if ((@(10, 11, 12, 14) -contains $intFamily) -and ($arrVersion.Count -gt 1)) {
                $listVersionCount = New-Object -TypeName 'System.Collections.Generic.List[string]'
                foreach ($objVersion in $arrVersion) {
                    $intCount = @($arrRuntime | Where-Object -FilterScript { $_.Version -eq $objVersion }).Count
                    $listVersionCount.Add(('{0} ({1})' -f (& $sbText $objVersion), $intCount))
                }
                $listFinding.Add(('{0}: {1} entries from {2} different versions: {3}' -f $strLabel, $arrRuntime.Count, $arrVersion.Count, ($listVersionCount -join ', ')))
            }

            foreach ($objEntry in $objGroup.Group) {
                if (($objEntry.MsiState -ne '') -and ($objEntry.MsiState -ne '5')) {
                    $listFinding.Add(('{0}: "{1}" is in Add or Remove Programs but Windows Installer reports state {2} (5 = installed)' -f $strLabel, $objEntry.Name, $objEntry.MsiState))
                }
                if ($objEntry.MsiVersion -ne '') {
                    $objMsiVersion = & $sbVersion $objEntry.MsiVersion
                    if (($null -ne $objMsiVersion) -and ($objMsiVersion -ne $objEntry.Version)) {
                        $listFinding.Add(('{0}: "{1}" shows {2} in Add or Remove Programs, Windows Installer has {3}' -f $strLabel, $objEntry.Name, (& $sbText $objEntry.Version), (& $sbText $objMsiVersion)))
                    }
                }
                if ($objEntry.Cached -eq 'missing') {
                    $listFinding.Add(('{0}: the cached installer package of "{1}" is missing' -f $strLabel, $objEntry.Name))
                }
            }

            $listFile = New-Object -TypeName 'System.Collections.Generic.List[string]'
            if ($boolCheckFiles -and ($null -ne $objNewest) -and $hashFolder.ContainsKey($strArch) -and $hashCore.ContainsKey($intFamily)) {
                $arrName = @($hashCore[$intFamily])
                if ($hashExtra.ContainsKey($intFamily)) { $arrName += @($hashExtra[$intFamily]) }
                foreach ($strFile in $arrName) {
                    if (($strFile -eq 'vcruntime140_1.dll') -and ($strArch -ne 'x64')) { continue }
                    $strPath = Join-Path -Path $hashFolder[$strArch] -ChildPath $strFile
                    if (-not (Test-Path -LiteralPath $strPath -PathType Leaf)) {
                        if (@($hashCore[$intFamily]) -contains $strFile) {
                            $listFile.Add(('{0} missing' -f $strFile))
                            $listFinding.Add(('{0}: {1} is missing from {2}' -f $strLabel, $strFile, $hashFolder[$strArch]))
                        }
                        continue
                    }
                    $objInfo = [System.Diagnostics.FileVersionInfo]::GetVersionInfo($strPath)
                    $objFileVersion = New-Object -TypeName 'System.Version' -ArgumentList $objInfo.FileMajorPart, $objInfo.FileMinorPart, $objInfo.FileBuildPart, 0
                    $listFile.Add(('{0} {1}' -f $strFile, (& $sbText $objFileVersion)))
                    if ($objFileVersion -ne $objNewest) {
                        $strCompare = 'older'
                        if ($objFileVersion -gt $objNewest) { $strCompare = 'newer' }
                        $listFinding.Add(('{0}: {1} is {2} ({3}) than the newest registered runtime ({4})' -f $strLabel, $strFile, $strCompare, (& $sbText $objFileVersion), (& $sbText $objNewest)))
                    }
                }
            }

            $listSummary.Add(('{0}: {1}' -f $strLabel, ($arrVersionText -join ', ')))
            $listGroup.Add([pscustomobject]@{
                    Family = $strLabel
                    Versions = ($arrVersionText -join ', ')
                    Entries = @($objGroup.Group | ForEach-Object -Process {
                            ('{0} | {1} | {2} | MSI state {3} {4} | cache {5}' -f $_.Name, (& $sbText $_.Version), $_.Kind, $_.MsiState, $_.MsiVersion, $_.Cached).Trim()
                        })
                    Files = $listFile.ToArray()
                })
        }

        if ($listEntry.Count -eq 0) {
            return [pscustomobject]@{
                Status = 'Healthy'
                Message = 'No Visual C++ runtime is registered.'
                CanRepair = $false
            }
        }
        $strSummary = ('{0} Visual C++ entries. {1}.' -f $listEntry.Count, ($listSummary -join '; '))
        $strStatus = 'Healthy'
        $strMessage = $strSummary
        if ($listFinding.Count -gt 0) {
            $strStatus = 'Issue'
            $strMessage = ('{0} Found: {1}.' -f $strSummary, ($listFinding -join '; '))
        }
        [pscustomobject]@{
            Status = $strStatus
            Message = $strMessage
            CanRepair = $false
            EntryCount = $listEntry.Count
            Groups = $listGroup.ToArray()
            Findings = $listFinding.ToArray()
        }
    }
}
