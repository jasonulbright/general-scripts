#Requires -Version 5.1
<#
.SYNOPSIS
    Runs the DotNetCleanup steps 1 to 4 in order.

.DESCRIPTION
    Step 1 creates a device collection for each installed Microsoft Windows Desktop Runtime.
    Step 2 downloads the matching Windows Desktop Runtime installers and writes catalog.json.
    Step 3 creates one ConfigMgr application per staged version and bitness and distributes its content.
    Step 4 deploys selected applications as Required Uninstall deployments to the matching collections.

    Use -SkipStep1, -SkipStep2, -SkipStep3, or -SkipStep4 to skip a step.
    -WhatIf is passed to every step that runs.
    The runner stops if a step fails.

.PARAMETER SiteCode
    ConfigMgr site code used by steps 1, 3 and 4. Default: MCM

.PARAMETER SqlServer
    SQL Server, or SMS Provider, used by steps 1 and 2. Steps 3 and 4 use it only to create the site PSDrive when needed.

.PARAMETER DatabaseName
    Site database name used by steps 1 and 2. Default: CM_DB

.PARAMETER DestinationRoot
    Staged folder for steps 2, 3 and 4. Can be a UNC path. Default: C:\temp\dotnet

.PARAMETER TargetsJsonPath
    Targets JSON path for steps 2 and 3. Default: <DestinationRoot>\cm-dotnet-targets.json

.PARAMETER FileServerPath
    Content share used by step 3. Default: \\fileserver\sccm$

.PARAMETER RemovalJsonPath
    Removal JSON used by step 4. Default: <DestinationRoot>\dotnet-removal.json

.EXAMPLE
    .\Invoke-DotNetCleanup.ps1 -SiteCode MCM -SqlServer cm01 -DestinationRoot '\\server\share\dotnet' -FileServerPath '\\fileserver\sccm$' -DistributionPointGroupName 'All DPs' -WhatIf
#>

[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$SiteCode,
    [string]$SqlServer,
    [string]$ProviderMachineName,
    [string]$DatabaseName,
    [string]$LimitingCollectionName = 'All Systems',
    [string]$CollectionFolderPath = 'DeviceCollection\Inventory\.NET Runtimes',
    [int]$RefreshDays = 7,
    [string]$NameFilter = 'Microsoft Windows Desktop Runtime - %',
    [int[]]$MajorVersions = @(5, 6, 7, 8, 9, 10),
    [string]$DestinationRoot = 'C:\temp\dotnet',
    [string]$TargetsJsonPath,
    [string]$FileServerPath = '\\fileserver\sccm$',
    [string]$RemovalJsonPath,
    [AllowEmptyString()]
    [string]$CollectionNamePrefix = '',
    [switch]$KeepLatest,
    [switch]$DoNotKeepLatest,
    [switch]$AskKeepLatest,
    [int[]]$ProtectedMajorVersions = @(10, 11),
    [string]$DistributionPointName,
    [Alias('DPGroupName')]
    [string]$DistributionPointGroupName,
    [switch]$SkipDistribution,
    [ValidateRange(1, 1440)]
    [int]$EstimatedRuntimeMins = 15,
    [ValidateRange(1, 1440)]
    [int]$MaximumRuntimeMins = 15,
    [switch]$SkipDownload,
    [switch]$Overwrite,
    [switch]$SkipStep1,
    [switch]$SkipStep2,
    [switch]$SkipStep3,
    [switch]$SkipStep4
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$script:runnerBound = $PSBoundParameters

$here = $PSScriptRoot
$steps = @(
    @{ Number = 1; Skip = [bool]$SkipStep1; File = 'Step1-Create-DotNetCollections.ps1' }
    @{ Number = 2; Skip = [bool]$SkipStep2; File = 'Step2-Download-DotNetDesktopRuntimes.ps1' }
    @{ Number = 3; Skip = [bool]$SkipStep3; File = 'Step3-New-DotNetDesktopRuntimeApps.ps1' }
    @{ Number = 4; Skip = [bool]$SkipStep4; File = 'Step4-Deploy-DotNetUninstall.ps1' }
)

function Get-StepArguments {
    param([Parameter(Mandatory)][int]$Number)

    $argsForStep = @{}
    switch ($Number) {
        1 {
            if (-not [string]::IsNullOrWhiteSpace($SiteCode)) { $argsForStep['SiteCode'] = $SiteCode }
            if (-not [string]::IsNullOrWhiteSpace($SqlServer)) { $argsForStep['SqlServer'] = $SqlServer }
            if (-not [string]::IsNullOrWhiteSpace($ProviderMachineName)) { $argsForStep['ProviderMachineName'] = $ProviderMachineName }
            if ($script:runnerBound.ContainsKey('DatabaseName') -and -not [string]::IsNullOrWhiteSpace($DatabaseName)) { $argsForStep['DatabaseName'] = $DatabaseName }
            $argsForStep['LimitingCollectionName'] = $LimitingCollectionName
            $argsForStep['CollectionFolderPath'] = $CollectionFolderPath
            $argsForStep['RefreshDays'] = $RefreshDays
            $argsForStep['NameFilter'] = $NameFilter
        }
        2 {
            if (-not [string]::IsNullOrWhiteSpace($SqlServer)) { $argsForStep['SqlServer'] = $SqlServer }
            if (-not [string]::IsNullOrWhiteSpace($ProviderMachineName)) { $argsForStep['ProviderMachineName'] = $ProviderMachineName }
            if (-not [string]::IsNullOrWhiteSpace($SiteCode)) { $argsForStep['SiteCode'] = $SiteCode }
            if ($script:runnerBound.ContainsKey('DatabaseName') -and -not [string]::IsNullOrWhiteSpace($DatabaseName)) { $argsForStep['DatabaseName'] = $DatabaseName }
            $argsForStep['NameFilter'] = $NameFilter
            $argsForStep['MajorVersions'] = $MajorVersions
            $argsForStep['DestinationRoot'] = $DestinationRoot
            if (-not [string]::IsNullOrWhiteSpace($TargetsJsonPath)) { $argsForStep['TargetsJsonPath'] = $TargetsJsonPath }
            if ($SkipDownload) { $argsForStep['SkipDownload'] = $true }
            if ($Overwrite) { $argsForStep['Overwrite'] = $true }
        }
        3 {
            if (-not [string]::IsNullOrWhiteSpace($SiteCode)) { $argsForStep['SiteCode'] = $SiteCode }
            if (-not [string]::IsNullOrWhiteSpace($SqlServer)) { $argsForStep['SqlServer'] = $SqlServer }
            if (-not [string]::IsNullOrWhiteSpace($ProviderMachineName)) { $argsForStep['ProviderMachineName'] = $ProviderMachineName }
            $argsForStep['DestinationRoot'] = $DestinationRoot
            if (-not [string]::IsNullOrWhiteSpace($TargetsJsonPath)) { $argsForStep['TargetsJsonPath'] = $TargetsJsonPath }
            $argsForStep['FileServerPath'] = $FileServerPath
            $argsForStep['MajorVersions'] = $MajorVersions
            if (-not [string]::IsNullOrWhiteSpace($DistributionPointName)) { $argsForStep['DistributionPointName'] = $DistributionPointName }
            if (-not [string]::IsNullOrWhiteSpace($DistributionPointGroupName)) { $argsForStep['DistributionPointGroupName'] = $DistributionPointGroupName }
            if ($SkipDistribution) { $argsForStep['SkipDistribution'] = $true }
            $argsForStep['EstimatedRuntimeMins'] = $EstimatedRuntimeMins
            $argsForStep['MaximumRuntimeMins'] = $MaximumRuntimeMins
        }
        4 {
            if (-not [string]::IsNullOrWhiteSpace($SiteCode)) { $argsForStep['SiteCode'] = $SiteCode }
            if (-not [string]::IsNullOrWhiteSpace($SqlServer)) { $argsForStep['SqlServer'] = $SqlServer }
            if (-not [string]::IsNullOrWhiteSpace($ProviderMachineName)) { $argsForStep['ProviderMachineName'] = $ProviderMachineName }
            $argsForStep['DestinationRoot'] = $DestinationRoot
            if (-not [string]::IsNullOrWhiteSpace($RemovalJsonPath)) { $argsForStep['RemovalJsonPath'] = $RemovalJsonPath }
            $argsForStep['CollectionNamePrefix'] = $CollectionNamePrefix
            if ($KeepLatest) { $argsForStep['KeepLatest'] = $true }
            if ($DoNotKeepLatest) { $argsForStep['DoNotKeepLatest'] = $true }
            if ($AskKeepLatest) { $argsForStep['AskKeepLatest'] = $true }
            $argsForStep['ProtectedMajorVersions'] = $ProtectedMajorVersions
        }
    }
    if ($WhatIfPreference) { $argsForStep['WhatIf'] = $true }
    return $argsForStep
}

if (-not $SkipStep3) {
    $hasDP = -not [string]::IsNullOrWhiteSpace($DistributionPointName)
    $hasDPGroup = -not [string]::IsNullOrWhiteSpace($DistributionPointGroupName)
    if ($hasDP -and $hasDPGroup) {
        throw 'Specify only one distribution target: -DistributionPointName or -DistributionPointGroupName, not both.'
    }
    if ($SkipDistribution -and ($hasDP -or $hasDPGroup)) {
        throw '-SkipDistribution cannot be combined with -DistributionPointName or -DistributionPointGroupName.'
    }
    if (-not $SkipDistribution -and -not $hasDP -and -not $hasDPGroup) {
        throw 'No distribution target specified for step 3. Pass -DistributionPointGroupName or -DistributionPointName, or pass -SkipDistribution.'
    }
    if ($EstimatedRuntimeMins -gt $MaximumRuntimeMins) {
        throw "-EstimatedRuntimeMins ($EstimatedRuntimeMins) cannot be greater than -MaximumRuntimeMins ($MaximumRuntimeMins)."
    }
}

$failed = $false
foreach ($step in $steps) {
    if ($step.Skip) {
        Write-Host ("Skipping step {0}." -f $step.Number)
        continue
    }
    $path = $here.TrimEnd('\') + '\' + $step.File
    if (-not (Test-Path -LiteralPath ('Microsoft.PowerShell.Core\FileSystem::' + $path))) {
        throw "Step script not found: $path"
    }
    Write-Host ''
    Write-Host ("===== Step {0}: {1} =====" -f $step.Number, $step.File)
    $stepArgs = Get-StepArguments -Number $step.Number
    $global:LASTEXITCODE = 0
    & $path @stepArgs
    if ($LASTEXITCODE -ne 0) {
        Write-Warning ("Step {0} failed with exit code {1}. Later steps were not run." -f $step.Number, $LASTEXITCODE)
        $failed = $true
        break
    }
}

if ($failed) { exit 1 }
