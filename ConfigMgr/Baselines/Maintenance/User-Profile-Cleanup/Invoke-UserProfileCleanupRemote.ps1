<#
.SYNOPSIS
    Runs the user profile cleanup on remote computers through PowerShell remoting (WinRM),
    or on this computer.

.DESCRIPTION
    Uses Invoke-UserProfileCleanup.ps1 and UserProfileCleanup.Engine.ps1 from this folder
    without a change. For each computer, the script:
        1. Opens a PowerShell session (WinRM).
        2. Copies the two files to a new temporary folder in %windir%\Temp on the target.
        3. Runs Invoke-UserProfileCleanup.ps1 there with the same settings, under the
           account of the session.
        4. Removes the temporary folder.
    The log stays on the target (default %windir%\CCM\Logs\UserProfileCleanup.log).

    The script is report-only by default: it passes -DetectOnly. Use -Remove to remove the
    profiles and orphaned items.

    With no -ComputerName, the script runs Invoke-UserProfileCleanup.ps1 on this computer.
    A -ComputerName or pipeline list that is empty stops the run. When the caller has
    $WhatIfPreference set, -Remove is not used.

    The session sets the execution policy of its own process to Bypass. When Group Policy
    sets the execution policy, that setting wins and the run can fail.

    Exit codes:
        0  The run finished. With -Remove, nothing failed. Without -Remove, nothing was found.
        1  Without -Remove: items were found and not removed.
        2  With -Remove: an item could not be removed. Or the engine or the copy failed.
           Or -ComputerName or the pipeline gave no computer name, and nothing ran.
        4  A remote computer did not answer (WinRM).
    With more than one computer, the code with the highest severity is returned
    (2, 4, 1, 0).

.PARAMETER ComputerName
    Computers: a short name, NetBIOS name, FQDN or IP address. Accepts pipeline input.

.PARAMETER Credential
    Credential for the remote connection. The account must be an administrator on the target.

.PARAMETER ThrottleLimit
    Most remote computers at the same time. Default: 32.

.PARAMETER Days
    Days of inactivity before a profile is cleaned up.

.PARAMETER ExcludeAccounts
    Wildcard patterns for accounts to keep.

.PARAMETER IncludeAccounts
    Wildcard patterns. When set, only matching accounts are cleaned. Default: '*'.

.PARAMETER Scope
    Kinds of item to clean. Default: StaleProfile, OrphanRegistration, OrphanProfileGuid,
    OrphanFolder.

.PARAMETER Remove
    Remove the items. Without it, the run only lists them.

.PARAMETER LogPath
    Log file on the target. Default: the default of Invoke-UserProfileCleanup.ps1.

.EXAMPLE
    .\Invoke-UserProfileCleanupRemote.ps1 -ComputerName TS01, TS02.contoso.com -Days 90

    Lists what a 90-day cleanup would remove on two servers.

.EXAMPLE
    Get-Content .\labs.txt | .\Invoke-UserProfileCleanupRemote.ps1 -Days 30 -ExcludeAccounts 'svc_*' -Remove

    Removes profiles unused for 30 days on a list of lab computers.

.NOTES
    Version: 1.0.20261214.0
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param (
    [Parameter(ValueFromPipeline = $true, ValueFromPipelineByPropertyName = $true)]
    [Alias('CN', 'DNSHostName', 'HostName')]
    [string[]]$ComputerName,

    [System.Management.Automation.PSCredential]$Credential,

    [ValidateRange(1, 1024)]
    [int]$ThrottleLimit = 32,

    [Parameter(Mandatory = $true)]
    [ValidateRange(1, 3650)]
    [int]$Days,

    [string[]]$ExcludeAccounts = @(),

    [string[]]$IncludeAccounts = @('*'),

    [ValidateSet('StaleProfile', 'OrphanRegistration', 'OrphanProfileGuid', 'OrphanFolder')]
    [string[]]$Scope = @('StaleProfile', 'OrphanRegistration', 'OrphanProfileGuid', 'OrphanFolder'),

    [switch]$Remove,

    [string]$LogPath
)

begin {
    $listComputer = New-Object -TypeName 'System.Collections.Generic.List[string]'

    function ConvertTo-CleanupResult {
        param (
            [string]$Name,
            [int]$ScriptExitCode,
            [string[]]$Output,
            [bool]$Removing
        )
        $intFound = 0
        $intFailed = 0
        foreach ($strLine in $Output) {
            if ($strLine -match '^Found (\d+), removed (\d+), failed (\d+)\.$') {
                $intFound = [int]$Matches[1]
                $intFailed = [int]$Matches[3]
            }
        }
        $intCode = 0
        $strStatus = 'Clean'
        if ($ScriptExitCode -eq 2) {
            $intCode = 2
            $strStatus = 'Error'
        } elseif ($Removing -and (($ScriptExitCode -eq 1) -or ($intFailed -gt 0))) {
            $intCode = 2
            $strStatus = 'RemoveFailed'
        } elseif ($Removing -and ($intFound -gt 0)) {
            $strStatus = 'Removed'
        } elseif ((-not $Removing) -and ($intFound -gt 0)) {
            $intCode = 1
            $strStatus = 'Found'
        } elseif ($ScriptExitCode -ne 0) {
            $intCode = 2
            $strStatus = 'Error'
        }
        [pscustomobject][ordered]@{
            ComputerName = $Name
            Status = $strStatus
            ExitCode = $intCode
            Message = ($Output | Select-Object -Last 1)
            Found = $intFound
            Failed = $intFailed
            Output = $Output
        }
    }
}

process {
    foreach ($strName in @($ComputerName)) {
        if (-not [string]::IsNullOrWhiteSpace($strName)) {
            $listComputer.Add($strName.Trim().TrimStart('\'))
        }
    }
}

end {
    # A WhatIf preference from the caller is a dry run: nothing is removed. It also must not
    # skip the copy to the target or the close of the sessions.
    if ($WhatIfPreference -and $Remove) {
        Write-Warning -Message '$WhatIfPreference is set: -Remove is not used.'
        $Remove = [switch]$false
    }
    $WhatIfPreference = $false
    $strInvoke = Join-Path -Path $PSScriptRoot -ChildPath 'Invoke-UserProfileCleanup.ps1'
    $strEngine = Join-Path -Path $PSScriptRoot -ChildPath 'UserProfileCleanup.Engine.ps1'
    foreach ($strFile in @($strInvoke, $strEngine)) {
        if (-not (Test-Path -LiteralPath $strFile -PathType Leaf)) {
            [Console]::Error.WriteLine(('File not found: {0}' -f $strFile))
            exit 2
        }
    }

    $hashArg = @{
        Days = $Days
        ExcludeAccounts = $ExcludeAccounts
        IncludeAccounts = $IncludeAccounts
        Scope = $Scope
    }
    if (-not $Remove) {
        $hashArg['DetectOnly'] = $true
    }
    if (-not [string]::IsNullOrEmpty($LogPath)) {
        $hashArg['LogPath'] = $LogPath
    }

    $listResult = New-Object -TypeName 'System.Collections.Generic.List[object]'
    if ($listComputer.Count -eq 0) {
        # A computer list that is empty must not run the cleanup here. powershell.exe -File sets
        # ExpectingInput with no pipeline; the script is then the only frame of the call stack.
        if ($PSBoundParameters.ContainsKey('ComputerName') -or ($MyInvocation.ExpectingInput -and (@(Get-PSCallStack).Count -gt 1))) {
            [Console]::Error.WriteLine('The computer list is empty. Nothing ran.')
            exit 2
        }
        $global:LASTEXITCODE = 0
        $arrOutput = @(& $strInvoke @hashArg | ForEach-Object -Process { [string]$_ })
        $listResult.Add((ConvertTo-CleanupResult -Name $env:COMPUTERNAME -ScriptExitCode $LASTEXITCODE -Output $arrOutput -Removing ([bool]$Remove)))
    } else {
        $arrName = @($listComputer | Select-Object -Unique)
        $hashSession = @{
            ComputerName = $arrName
            ThrottleLimit = $ThrottleLimit
            ErrorAction = 'SilentlyContinue'
            ErrorVariable = 'arrSessionError'
        }
        if ($null -ne $Credential) {
            $hashSession['Credential'] = $Credential
        }
        $arrSessionError = @()
        $arrSession = @(New-PSSession @hashSession)
        foreach ($strName in $arrName) {
            if (@($arrSession | Where-Object -FilterScript { $_.ComputerName -eq $strName }).Count -gt 0) {
                continue
            }
            $strMessage = 'The session did not open.'
            foreach ($objError in @($arrSessionError)) {
                if (([string]$objError.TargetObject -eq $strName) -or ([string]$objError.CategoryInfo.TargetName -eq $strName)) {
                    $strMessage = $objError.Exception.Message
                    break
                }
            }
            $listResult.Add([pscustomobject][ordered]@{
                ComputerName = $strName
                Status = 'Unreachable'
                ExitCode = 4
                Message = $strMessage
                Found = 0
                Failed = 0
                Output = @()
            })
        }
        try {
            foreach ($objSession in $arrSession) {
                try {
                    $strRemoteFolder = Invoke-Command -Session $objSession -ErrorAction Stop -ScriptBlock {
                        $strFolder = Join-Path -Path $env:windir -ChildPath ('Temp\UserProfileCleanup-' + [guid]::NewGuid().ToString('N'))
                        [void](New-Item -Path $strFolder -ItemType Directory -Force)
                        $strFolder
                    }
                    Copy-Item -LiteralPath $strInvoke, $strEngine -Destination $strRemoteFolder -ToSession $objSession -ErrorAction Stop
                    $objRun = Invoke-Command -Session $objSession -ErrorAction Stop -ArgumentList $strRemoteFolder, $hashArg -ScriptBlock {
                        param ([string]$Folder, [hashtable]$Argument)
                        Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass -Force -ErrorAction SilentlyContinue
                        $global:LASTEXITCODE = 0
                        try {
                            $arrOut = @(& (Join-Path -Path $Folder -ChildPath 'Invoke-UserProfileCleanup.ps1') @Argument | ForEach-Object -Process { [string]$_ })
                            $intCode = $LASTEXITCODE
                        } catch {
                            $arrOut = @(('FAILED run stopped by an error: {0}' -f $_.Exception.Message))
                            $intCode = 2
                        } finally {
                            Remove-Item -LiteralPath $Folder -Recurse -Force -ErrorAction SilentlyContinue
                        }
                        [pscustomobject]@{
                            ExitCode = $intCode
                            Output = $arrOut
                        }
                    }
                    $listResult.Add((ConvertTo-CleanupResult -Name $objSession.ComputerName -ScriptExitCode ([int]$objRun.ExitCode) -Output @($objRun.Output) -Removing ([bool]$Remove)))
                } catch {
                    $listResult.Add([pscustomobject][ordered]@{
                        ComputerName = $objSession.ComputerName
                        Status = 'Error'
                        ExitCode = 2
                        Message = $_.Exception.Message
                        Found = 0
                        Failed = 0
                        Output = @()
                    })
                }
            }
        } finally {
            $arrSession | Remove-PSSession -ErrorAction SilentlyContinue
        }
    }

    $listResult
    $arrCode = @($listResult | ForEach-Object -Process { [int]$_.ExitCode })
    foreach ($intCode in @(2, 4, 1)) {
        if ($arrCode -contains $intCode) {
            exit $intCode
        }
    }
    exit 0
}
