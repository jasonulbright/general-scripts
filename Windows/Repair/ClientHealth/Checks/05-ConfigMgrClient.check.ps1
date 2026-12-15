# Check definition of the ScriptBlock kind. The module runs this file and reads the
# hashtable that it returns. Test and Repair run on the target (Invoke-Command) or on
# this computer. Each one gets the settings hashtable as its only argument and returns
# one object with Status and Message. Test must not change anything.
@{
    Id = 'ConfigMgrClient'
    Name = 'ConfigMgr client service'
    ColumnTitle = 'CM Client Svc'
    Description = 'Checks that the ConfigMgr client (CcmExec) is installed, set to start automatically and running.'
    Kind = 'ScriptBlock'
    Default = $true
    DetectsProblems = $true
    Settings = @{}
    RepairDescription = 'Set the CcmExec service to start automatically and start it.'

    Test = {
        param([hashtable]$Settings)
        $null = $Settings
        $objService = Get-CimInstance -ClassName 'Win32_Service' -Filter "Name='CcmExec'" -ErrorAction SilentlyContinue
        if ($null -eq $objService) {
            return [pscustomobject]@{
                Status = 'NotRun'
                Message = 'The ConfigMgr client is not installed (no CcmExec service).'
                CanRepair = $false
            }
        }
        $strVersion = ''
        try {
            $objClient = Get-CimInstance -Namespace 'root\ccm' -ClassName 'SMS_Client' -ErrorAction Stop
            $strVersion = [string]$objClient.ClientVersion
        } catch {
            $strVersion = 'unknown (root\ccm did not answer)'
        }
        if (($objService.State -eq 'Running') -and ($objService.StartMode -eq 'Auto')) {
            return [pscustomobject]@{
                Status = 'Healthy'
                Message = ('CcmExec is running and starts automatically. Client version {0}.' -f $strVersion)
                ClientVersion = $strVersion
            }
        }
        [pscustomobject]@{
            Status = 'Issue'
            Message = ('CcmExec is {0}, start mode {1}. Client version {2}.' -f $objService.State, $objService.StartMode, $strVersion)
            ClientVersion = $strVersion
        }
    }

    Repair = {
        param([hashtable]$Settings)
        if ($Settings.WhatIf) {
            return [pscustomobject]@{
                Status = 'Issue'
                Message = 'What if: set CcmExec to start automatically and start it.'
            }
        }
        try {
            Set-Service -Name 'CcmExec' -StartupType 'Automatic' -ErrorAction Stop
            Start-Service -Name 'CcmExec' -ErrorAction Stop
            $objService = Get-Service -Name 'CcmExec' -ErrorAction Stop
            $objService.WaitForStatus('Running', [TimeSpan]::FromSeconds(60))
            [pscustomobject]@{
                Status = 'Repaired'
                Message = 'CcmExec starts automatically and is running.'
            }
        } catch {
            [pscustomobject]@{
                Status = 'RepairFailed'
                Message = ('CcmExec did not start: {0}' -f $_.Exception.Message)
            }
        }
    }
}
