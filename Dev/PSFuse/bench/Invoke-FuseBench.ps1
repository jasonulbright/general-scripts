<#
.SYNOPSIS
    Runs the PSFuse benchmark suite.

.DESCRIPTION
    Runs the sections one after the other, each in a new pwsh process, and never two at the same time. Writes the raw
    timings, the environment and a summary to the result folder. A section that fails is recorded in sections.csv,
    and the suite continues.

.PARAMETER Section
    Section names or wildcard patterns. The default is all sections. One comma-separated string is also accepted,
    because "pwsh -File" cannot pass an array.

.PARAMETER ResultPath
    The folder for the results. The default is the results folder of the experiment.

.PARAMETER Quick
    Uses fewer repetitions. Use it to check the scripts, not to publish numbers.

.EXAMPLE
    .\bench\Invoke-FuseBench.ps1
    Runs the full suite.

.EXAMPLE
    .\bench\Invoke-FuseBench.ps1 -Section 'tiny', 'families-1000' -Quick -ResultPath C:\Temp\fuse
    Checks two sections without a change to the published results.

.NOTES
    Version: 1.0.20261226.0
#>
#Requires -Version 7.0
[CmdletBinding()]
[OutputType([void])]
param (
    [ValidateNotNullOrEmpty()]
    [string[]]$Section = @('*'),

    [ValidateNotNullOrEmpty()]
    [string]$ResultPath = (Join-Path -Path $PSScriptRoot -ChildPath '../results'),

    [switch]$Quick
)

$ErrorActionPreference = 'Stop'
if (-not $IsWindows) {
    throw 'This suite needs Windows: it uses CIM classes and DLL files of the system folder.'
}
. (Join-Path -Path $PSScriptRoot -ChildPath 'FuseBench.Common.ps1')

$ResultPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($ResultPath)
[void][System.IO.Directory]::CreateDirectory($ResultPath)
$strHost = [Environment]::ProcessPath
$strSectionScript = Join-Path -Path $PSScriptRoot -ChildPath 'Invoke-FuseBenchSection.ps1'
$strProbeScript = Join-Path -Path $PSScriptRoot -ChildPath 'Invoke-FuseBenchProbe.ps1'
$hashtableSuite = Import-PowerShellDataFile -LiteralPath (Join-Path -Path $PSScriptRoot -ChildPath 'Suite.psd1')
$intProbeRepetition = if ($Quick) { 1 } else { 3 }

$arrSections = @(
    'compile', 'tiny', 'families-1000', 'families-10000', 'families-100000', 'selectivity', 'shapes', 'fallback',
    'oneshot', 'memory', 'families-500000', 'families-1000000'
)
$arrPatterns = @($Section | ForEach-Object -Process { $_.Split(',').Trim() })
$arrSelected = @(foreach ($strSection in $arrSections) {
        foreach ($strPattern in $arrPatterns) {
            if ($strSection -like $strPattern) {
                $strSection
                break
            }
        }
    })
if ($arrSelected.Count -eq 0) {
    throw ("No section matches: {0}" -f ($Section -join ', '))
}

$objProcessor = Get-CimInstance -ClassName Win32_Processor | Select-Object -First 1
$objSystem = Get-CimInstance -ClassName Win32_ComputerSystem
$objOperatingSystem = Get-CimInstance -ClassName Win32_OperatingSystem
[ordered]@{
    Date = [DateTime]::Now.ToString('yyyy-MM-dd')
    PowerShell = $PSVersionTable.PSVersion.ToString()
    DotNet = [System.Runtime.InteropServices.RuntimeInformation]::FrameworkDescription
    OperatingSystem = '{0} {1}' -f $objOperatingSystem.Caption, $objOperatingSystem.Version
    Processor = $objProcessor.Name.Trim()
    LogicalProcessors = [Environment]::ProcessorCount
    MemoryGB = [Math]::Round($objSystem.TotalPhysicalMemory / 1GB)
    ServerGC = [System.Runtime.GCSettings]::IsServerGC
    Quick = [bool]$Quick
} | ConvertTo-Json | Set-Content -LiteralPath (Join-Path -Path $ResultPath -ChildPath 'environment.json') -Encoding utf8NoBOM

$strSectionLog = Join-Path -Path $ResultPath -ChildPath 'sections.csv'
$hashtableLog = [ordered]@{}
if (Test-Path -LiteralPath $strSectionLog) {
    foreach ($objRow in (Import-Csv -LiteralPath $strSectionLog)) {
        $hashtableLog[$objRow.Section] = $objRow
    }
}

foreach ($strSection in $arrSelected) {
    # The load of all other processes, sampled while the suite itself is idle.
    $arrLoad = foreach ($intSample in 1..5) {
        (Get-CimInstance -ClassName Win32_Processor | Measure-Object -Property LoadPercentage -Average).Average
        Start-Sleep -Milliseconds 500
    }
    $dblLoad = Get-FuseMedian -Value $arrLoad
    Write-Host ('{0} {1} (CPU load before the start: {2:N0} percent)' -f [DateTime]::Now.ToString('HH:mm:ss'), $strSection, $dblLoad)
    $objWatch = [System.Diagnostics.Stopwatch]::StartNew()
    $listFailures = [System.Collections.Generic.List[string]]::new()

    if ($strSection -in 'compile', 'oneshot', 'memory') {
        $arrProbes = @(foreach ($intRun in 1..$intProbeRepetition) {
                foreach ($hashtablePipeline in $hashtableSuite.Pipelines) {
                    if ($strSection -eq 'compile') {
                        @{ Case = $hashtablePipeline.Name; Size = 1; Engine = 'fused'; Run = $intRun }
                        continue
                    }
                    if (($strSection -eq 'oneshot' -and -not $hashtablePipeline.OneShot) -or ($strSection -eq 'memory' -and -not $hashtablePipeline.Memory)) {
                        continue
                    }
                    $arrSizes = if ($strSection -eq 'memory') { @(500000) } else { @(1000, 10000, 30000, 100000, 300000) }
                    foreach ($intSize in $arrSizes) {
                        foreach ($strEngine in 'stock', 'fused') {
                            @{ Case = $hashtablePipeline.Name; Size = $intSize; Engine = $strEngine; Run = $intRun }
                        }
                    }
                }
            })
        $listRows = [System.Collections.Generic.List[pscustomobject]]::new()
        foreach ($hashtableProbe in ($arrProbes | Get-Random -Count $arrProbes.Count -SetSeed 20261226)) {
            $strLine = & $strHost -NoProfile -File $strProbeScript -Mode $strSection -Case $hashtableProbe.Case -Size $hashtableProbe.Size -Engine $hashtableProbe.Engine |
                Select-Object -Last 1
            if ($LASTEXITCODE -ne 0 -or -not $strLine) {
                $listFailures.Add($hashtableProbe.Case)
                continue
            }
            $objRow = $strLine | ConvertFrom-Json
            $objRow | Add-Member -NotePropertyName 'Run' -NotePropertyValue $hashtableProbe.Run
            $listRows.Add($objRow)
        }
        $listRows | Sort-Object -Property Case, Size, Engine, Run |
            Export-Csv -LiteralPath (Join-Path -Path $ResultPath -ChildPath "raw-$strSection.csv") -Encoding utf8NoBOM
    } else {
        $arrArguments = @('-NoProfile', '-File', $strSectionScript, '-Section', $strSection, '-ResultPath', $ResultPath)
        if ($Quick) {
            $arrArguments = $arrArguments + '-Quick'
        }
        & $strHost $arrArguments
        if ($LASTEXITCODE -ne 0) {
            $listFailures.Add("exit code $LASTEXITCODE")
        }
    }

    $hashtableLog[$strSection] = [pscustomobject]@{
        Section = $strSection
        Seconds = [Math]::Round($objWatch.Elapsed.TotalSeconds, 1)
        CpuLoadBeforePercent = [Math]::Round($dblLoad, 0)
        Failures = $listFailures -join '; '
    }
    $hashtableLog.Values | Export-Csv -LiteralPath $strSectionLog -Encoding utf8NoBOM
}

& (Join-Path -Path $PSScriptRoot -ChildPath 'New-FuseSummary.ps1') -ResultPath $ResultPath
