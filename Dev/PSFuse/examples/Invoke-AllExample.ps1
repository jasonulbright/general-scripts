<#
.SYNOPSIS
    Runs all PSFuse examples and stores their timings.

.DESCRIPTION
    Runs each example in a new pwsh process, one after the other, and writes examples.csv to the result folder.

.PARAMETER ResultPath
    The folder for examples.csv. The default is the results folder of the experiment.

.EXAMPLE
    .\examples\Invoke-AllExample.ps1

.NOTES
    Version: 1.0.20261226.0
#>
#Requires -Version 7.0
[CmdletBinding()]
[OutputType([void])]
param (
    [ValidateNotNullOrEmpty()]
    [string]$ResultPath = (Join-Path -Path $PSScriptRoot -ChildPath '../results')
)

$ErrorActionPreference = 'Stop'
$ResultPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($ResultPath)
# The number of pipelines that run in their own process. Zero means one process for the full script.
$hashtableScripts = [ordered]@{
    'Measure-CsvExport.ps1' = 4
    'Get-InventoryReport.ps1' = 4
    'Get-LogSummary.ps1' = 3
    'New-ReportLine.ps1' = 3
    'Invoke-RepeatedReport.ps1' = 0
    'Use-OptionalAccelerator.ps1' = 0
}
foreach ($strScript in $hashtableScripts.Keys) {
    $arrSteps = if ($hashtableScripts[$strScript] -gt 0) { @(1..$hashtableScripts[$strScript]) } else { @(0) }
    foreach ($intStep in $arrSteps) {
        Write-Host ("{0} {1}" -f $strScript, $intStep)
        $arrArguments = @('-NoProfile', '-File', (Join-Path -Path $PSScriptRoot -ChildPath $strScript), '-ResultPath', $ResultPath)
        if ($intStep -gt 0) {
            $arrArguments = $arrArguments + @('-Step', $intStep)
        }
        & ([Environment]::ProcessPath) $arrArguments
        if ($LASTEXITCODE -ne 0) {
            Write-Warning ("{0} failed with exit code {1}" -f $strScript, $LASTEXITCODE)
        }
    }
}
