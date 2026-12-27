<#
.SYNOPSIS
    Example C: finds the noisy sources in a set of log events.

.DESCRIPTION
    Creates synthetic log events and log lines in memory and runs three reports: failures by source, the top 10
    sources, and a filter on raw text lines. It does not read the event log of the computer.

.PARAMETER EventCount
    The number of events.

.PARAMETER Step
    The number of one pipeline of the example. Zero runs all pipelines on the same data in one process.

.PARAMETER ResultPath
    The folder for examples.csv. Without it the script only prints the result.

.EXAMPLE
    .\examples\Get-LogSummary.ps1 -EventCount 50000

.NOTES
    Version: 1.0.20261226.0
#>
#Requires -Version 7.0
[CmdletBinding()]
[OutputType([void])]
param (
    [ValidateRange(100, 5000000)]
    [int]$EventCount = 300000,

    [ValidateRange(0, 10)]
    [int]$Step = 0,

    [string]$ResultPath = ''
)

$ErrorActionPreference = 'Stop'
. (Join-Path -Path $PSScriptRoot -ChildPath 'FuseExample.Common.ps1')

$arrLevels = @('Information', 'Information', 'Warning', 'Information', 'Error')
$arrTexts = @('service started', 'request completed', 'connection timeout after 30 s', 'cache refreshed', 'access denied for client', 'retry 3 failed', 'queue is empty')
$objWatch = [System.Diagnostics.Stopwatch]::StartNew()
$arrEvents = @(for ($intEvent = 1; $intEvent -le $EventCount; $intEvent++) {
        [pscustomobject]@{
            EventId = 1000 + $intEvent % 60
            Level = $arrLevels[$intEvent % 5]
            Source = "Service$(($intEvent * 7919L) % 250)"
            Message = "$($arrTexts[$intEvent % 7]) (id $intEvent)"
        }
    })
$arrLines = @(foreach ($objEvent in $arrEvents) {
        "$($objEvent.Level) $($objEvent.Source) $($objEvent.Message)"
    })
$dblLoad = $objWatch.Elapsed.TotalMilliseconds

$arrRows = @(
    if ($Step -in 0, 1) {
        Measure-FuseExample -Example 'C Log events' -Step 'failures by source' -InputObject $arrEvents -LoadMs $dblLoad -Pipeline @'
Where-Object { $_.Message -match "timeout|denied|failed" } | Group-Object -Property Source, Level -NoElement
'@
    }
    if ($Step -in 0, 2) {
        Measure-FuseExample -Example 'C Log events' -Step 'top 10 sources' -InputObject $arrEvents -LoadMs $dblLoad -Pipeline @'
Where-Object { $_.Level -eq "Error" -and $_.Message -match "timeout|denied|failed" } | Group-Object -Property Source | Sort-Object -Property Count, Name -Descending | Select-Object -First 10 | ForEach-Object { "$($_.Count) $($_.Name)" }
'@
    }
    if ($Step -in 0, 3) {
        Measure-FuseExample -Example 'C Log events' -Step 'filter raw text lines' -InputObject $arrLines -LoadMs $dblLoad -Pipeline @'
Where-Object { $_ -match "^Error .*(timeout|denied)" }
'@
    }
)

Save-FuseExample -Row $arrRows -ResultPath $ResultPath
