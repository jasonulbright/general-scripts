# Check definition of the ScriptBlock kind: free space on the local fixed drives.
# A drive passes when it has at least MinFreeGB of free space AND at least
# MinFreePercent of its size free. It fails when either limit is missed.
# 40 GB is the free space that a Windows feature update needs. The 20 percent limit is
# added: a large drive with only 40 GB free wears out faster (the drive has little room
# to spread writes) and reads and writes more slowly.
# The check reads Win32_LogicalDisk (DriveType 3, fixed disks), the same class that
# ConfigMgr\Client\client-check\client-check.ps1 reads for its disk table.
# The check reports only. Which files to remove needs a judgment per computer.
@{
    Id = 'DiskSpace'
    Name = 'Low disk space'
    ColumnTitle = 'Disk Space'
    Description = 'Finds a local fixed drive with too little free space: less than 40 GB free or less than 20 percent free.'
    Kind = 'ScriptBlock'
    Default = $true
    DetectsProblems = $true
    # Change these with -CheckParameter @{ DiskSpace = @{ MinFreeGB = 20 } }.
    # MinFreeGB: free space in GB that a drive needs (0 = off).
    # MinFreePercent: free space in percent of the drive size that a drive needs (0 = off).
    # Drives: 'System' checks the Windows drive only; 'All' checks every fixed drive.
    Settings = @{
        MinFreeGB = 40
        MinFreePercent = 20
        Drives = 'System'
    }
    ManualAction = 'Free space on the drive: run Disk Cleanup or Storage Sense, clean the ConfigMgr client cache (ConfigMgr\Baselines\Maintenance\CCM-Cache-Cleanup), remove stale user profiles (ConfigMgr\Baselines\Maintenance\User-Profile-Cleanup), move orphaned installer files (Windows\Repair\Find-OrphanedInstallerFiles.ps1), or add disk space.'

    Test = {
        param([hashtable]$Settings)
        $dblMinGB = 40
        $dblMinPercent = 20
        $strDrives = 'System'
        if ($Settings.ContainsKey('MinFreeGB')) { $dblMinGB = [double]$Settings['MinFreeGB'] }
        if ($Settings.ContainsKey('MinFreePercent')) { $dblMinPercent = [double]$Settings['MinFreePercent'] }
        if ($Settings.ContainsKey('Drives')) { $strDrives = [string]$Settings['Drives'] }

        if (($dblMinGB -le 0) -and ($dblMinPercent -le 0)) {
            return [pscustomobject]@{
                Status = 'NotRun'
                Message = 'Both limits (MinFreeGB and MinFreePercent) are 0, so nothing is checked. Set at least one.'
                CanRepair = $false
            }
        }

        try {
            $arrDisk = @(Get-CimInstance -ClassName 'Win32_LogicalDisk' -Filter 'DriveType=3' -ErrorAction Stop)
        } catch {
            return [pscustomobject]@{
                Status = 'Error'
                Message = ('The disks did not answer: {0}' -f $_.Exception.Message)
                CanRepair = $false
            }
        }
        if ($strDrives -ne 'All') {
            $strSystemDrive = [string]$env:SystemDrive
            $arrDisk = @($arrDisk | Where-Object -FilterScript { $_.DeviceID -eq $strSystemDrive })
        }
        if ($arrDisk.Count -eq 0) {
            return [pscustomobject]@{
                Status = 'NotRun'
                Message = 'No fixed drive to check.'
                CanRepair = $false
            }
        }

        $listDrive = New-Object -TypeName 'System.Collections.Generic.List[object]'
        $listFinding = New-Object -TypeName 'System.Collections.Generic.List[string]'
        $listSkipped = New-Object -TypeName 'System.Collections.Generic.List[string]'
        foreach ($objDisk in $arrDisk) {
            # A locked or unreadable volume can return no size. It is not a full drive.
            if (($null -eq $objDisk.Size) -or ($null -eq $objDisk.FreeSpace)) {
                $listSkipped.Add([string]$objDisk.DeviceID)
                continue
            }
            $dblSizeGB = [math]::Round(([double]$objDisk.Size / 1GB), 1)
            # The shown values are cut down (not rounded up), so a drive under the limit never shows the limit.
            $dblFreeGB = [math]::Floor(([double]$objDisk.FreeSpace / 1GB) * 10) / 10
            $dblFreePercent = 0
            if ($objDisk.Size -gt 0) {
                $dblFreePercent = [math]::Floor((([double]$objDisk.FreeSpace * 100) / [double]$objDisk.Size) * 10) / 10
            }
            # The verdict uses the unrounded values.
            $boolLowGB = ($dblMinGB -gt 0) -and (([double]$objDisk.FreeSpace / 1GB) -lt $dblMinGB)
            $boolLowPercent = ($dblMinPercent -gt 0) -and (($objDisk.Size -le 0) -or ((([double]$objDisk.FreeSpace * 100) / [double]$objDisk.Size) -lt $dblMinPercent))
            $boolLow = $boolLowGB -or $boolLowPercent
            $listDrive.Add([pscustomobject]@{
                    Drive = [string]$objDisk.DeviceID
                    SizeGB = $dblSizeGB
                    FreeGB = $dblFreeGB
                    FreePercent = $dblFreePercent
                    Low = $boolLow
                })
            if ($boolLow) {
                $listFinding.Add(('{0} has {1} GB free ({2}% of {3} GB)' -f $objDisk.DeviceID, $dblFreeGB, $dblFreePercent, $dblSizeGB))
            }
        }

        if ($listDrive.Count -eq 0) {
            return [pscustomobject]@{
                Status = 'NotRun'
                Message = ('The drive size is not readable: {0}.' -f ($listSkipped -join ', '))
                CanRepair = $false
            }
        }
        $strLimit = ('limit: at least {0} GB and {1}%' -f $dblMinGB, $dblMinPercent)
        $arrText = @($listDrive | ForEach-Object -Process { '{0} {1} GB free ({2}%)' -f $_.Drive, $_.FreeGB, $_.FreePercent })
        $strStatus = 'Healthy'
        $strMessage = ('{0}; {1}.' -f ($arrText -join '; '), $strLimit)
        if ($listSkipped.Count -gt 0) {
            $strMessage = ('{0} Skipped (size not readable): {1}.' -f $strMessage, ($listSkipped -join ', '))
        }
        if ($listFinding.Count -gt 0) {
            $strStatus = 'Issue'
            $strMessage = ('Low disk space: {0}; {1}.' -f ($listFinding -join '; '), $strLimit)
        }
        [pscustomobject]@{
            Status = $strStatus
            Message = $strMessage
            CanRepair = $false
            Drives = $listDrive.ToArray()
            LowCount = $listFinding.Count
        }
    }
}
