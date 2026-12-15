# Check definition of the ScriptBlock kind: the ConfigMgr client cache (ccmcache).
# The cache calls are the ones in ConfigMgr\Baselines\Maintenance\CCM-Cache-Cleanup (Discovery.ps1 and Remediation.ps1):
# the client's UIResource.UIResourceMgr COM object, ContentSize in KB, and the
# PERSIST_IN_CACHE flag (0x200) that keeps content such as VPN clients in the cache.
# The repair uses DeleteCacheElement (not DeleteCacheElementEx), so content that is in
# use or downloading stays.
@{
    Id = 'CcmCache'
    Name = 'ConfigMgr client cache'
    ColumnTitle = 'CCMCache'
    Description = 'Counts the items in the ConfigMgr client cache (ccmcache) and their size, and finds a cache that is too full or holds too much content that can be removed.'
    Kind = 'ScriptBlock'
    Default = $true
    DetectsProblems = $true
    # Change these with -CheckParameter @{ CcmCache = @{ MaxNonPersistentMB = 10240 } }.
    # MaxNonPersistentMB: content that can be removed, in MB (20480 = the baseline's 20 GB).
    # MinFreePercent: free space of the configured cache size, in percent (0 = off).
    # MaxItemCount: number of items that can be removed (0 = off).
    Settings = @{
        MaxNonPersistentMB = 20480
        MinFreePercent = 10
        MaxItemCount = 0
    }
    RepairDescription = 'Delete the cache items that are not marked "Persist in client cache" and are not in use, through the client cache API.'

    Test = {
        param([hashtable]$Settings)
        $intMaxMB = 20480
        $intMinFree = 10
        $intMaxCount = 0
        if ($Settings.ContainsKey('MaxNonPersistentMB')) { $intMaxMB = [int]$Settings['MaxNonPersistentMB'] }
        if ($Settings.ContainsKey('MinFreePercent')) { $intMinFree = [int]$Settings['MinFreePercent'] }
        if ($Settings.ContainsKey('MaxItemCount')) { $intMaxCount = [int]$Settings['MaxItemCount'] }

        $objService = Get-CimInstance -ClassName 'Win32_Service' -Filter "Name='CcmExec'" -ErrorAction SilentlyContinue
        if ($null -eq $objService) {
            return [pscustomobject]@{
                Status = 'NotRun'
                Message = 'The ConfigMgr client is not installed (no CcmExec service).'
                CanRepair = $false
            }
        }

        $listItem = New-Object -TypeName 'System.Collections.Generic.List[object]'
        $intCacheSizeMB = 0
        $strLocation = ''
        $strSource = 'UIResource.UIResourceMgr'
        try {
            $objResource = New-Object -ComObject 'UIResource.UIResourceMgr'
            $objCache = $objResource.GetCacheInfo()
            $intCacheSizeMB = [int64]$objCache.TotalSize
            $strLocation = [string]$objCache.Location
            foreach ($objElement in @($objCache.GetCacheElements())) {
                $intFlags = 0
                if ($null -ne $objElement.ContentFlags) { $intFlags = [int]$objElement.ContentFlags }
                $listItem.Add([pscustomobject]@{
                        ContentId = [string]$objElement.ContentId
                        Version = [string]$objElement.ContentVersion
                        SizeKB = [int64]$objElement.ContentSize
                        Persist = [bool]($intFlags -band 0x200)
                        LastReferenced = [string]$objElement.LastReferenceTime
                    })
            }
        } catch {
            # The COM object can fail in some sessions. The cache WMI classes give the same
            # counts (read only; the repair needs the COM object).
            $strSource = 'root\ccm\SoftMgmtAgent'
            try {
                $objConfig = Get-CimInstance -Namespace 'root\ccm\SoftMgmtAgent' -ClassName 'CacheConfig' -ErrorAction Stop | Select-Object -First 1
                if ($null -ne $objConfig) {
                    $intCacheSizeMB = [int64]$objConfig.Size
                    $strLocation = [string]$objConfig.Location
                }
                foreach ($objElement in @(Get-CimInstance -Namespace 'root\ccm\SoftMgmtAgent' -ClassName 'CacheInfoEx' -ErrorAction Stop)) {
                    $listItem.Add([pscustomobject]@{
                            ContentId = [string]$objElement.ContentId
                            Version = [string]$objElement.ContentVer
                            SizeKB = [int64]$objElement.ContentSize
                            Persist = [bool]$objElement.PersistInCache
                            LastReferenced = [string]$objElement.LastReferenced
                        })
                }
            } catch {
                return [pscustomobject]@{
                    Status = 'Error'
                    Message = ('The client cache did not answer: {0}' -f $_.Exception.Message)
                    CanRepair = $false
                }
            }
        }

        $arrRemovable = @($listItem | Where-Object -FilterScript { -not $_.Persist })
        # Measure-Object on an empty list has no Sum property under strict mode.
        $lngTotalKB = [int64]0
        foreach ($objItem in $listItem) { $lngTotalKB += $objItem.SizeKB }
        $lngRemovableKB = [int64]0
        foreach ($objItem in $arrRemovable) { $lngRemovableKB += $objItem.SizeKB }
        $intTotalMB = [math]::Round($lngTotalKB / 1024)
        $intRemovableMB = [math]::Round($lngRemovableKB / 1024)
        $intPersistCount = $listItem.Count - $arrRemovable.Count
        $intFreePercent = 100
        if ($intCacheSizeMB -gt 0) {
            $intFreePercent = [math]::Floor((($intCacheSizeMB - $intTotalMB) * 100) / $intCacheSizeMB)
            if ($intFreePercent -lt 0) { $intFreePercent = 0 }
        }

        $listFinding = New-Object -TypeName 'System.Collections.Generic.List[string]'
        if ($intRemovableMB -gt $intMaxMB) {
            $listFinding.Add(('{0} MB of removable content (limit {1} MB)' -f $intRemovableMB, $intMaxMB))
        }
        if (($intMinFree -gt 0) -and ($intCacheSizeMB -gt 0) -and ($intFreePercent -lt $intMinFree)) {
            $listFinding.Add(('{0}% of the {1} MB cache is free (limit {2}%)' -f $intFreePercent, $intCacheSizeMB, $intMinFree))
        }
        if (($intMaxCount -gt 0) -and ($arrRemovable.Count -gt $intMaxCount)) {
            $listFinding.Add(('{0} removable items (limit {1})' -f $arrRemovable.Count, $intMaxCount))
        }

        $strSummary = ('{0} items, {1} MB of a {2} MB cache; {3} items ({4} MB) can be removed, {5} are kept (persist).' -f $listItem.Count, $intTotalMB, $intCacheSizeMB, $arrRemovable.Count, $intRemovableMB, $intPersistCount)
        $strStatus = 'Healthy'
        $strMessage = $strSummary
        if ($listFinding.Count -gt 0) {
            $strStatus = 'Issue'
            $strMessage = ('{0} {1}.' -f $strSummary, ($listFinding -join '; '))
        }
        [pscustomobject]@{
            Status = $strStatus
            Message = $strMessage
            CanRepair = ($arrRemovable.Count -gt 0)
            Source = $strSource
            Location = $strLocation
            CacheSizeMB = $intCacheSizeMB
            ItemCount = $listItem.Count
            UsedMB = $intTotalMB
            FreePercent = $intFreePercent
            RemovableCount = $arrRemovable.Count
            RemovableMB = $intRemovableMB
            PersistCount = $intPersistCount
        }
    }

    Repair = {
        param([hashtable]$Settings)
        try {
            $objResource = New-Object -ComObject 'UIResource.UIResourceMgr'
            $objCache = $objResource.GetCacheInfo()
            $arrRemovable = @($objCache.GetCacheElements() | Where-Object -FilterScript { -not ($_.ContentFlags -band 0x200) })
        } catch {
            return [pscustomobject]@{
                Status = 'RepairFailed'
                Message = ('The client cache COM object did not answer: {0}' -f $_.Exception.Message)
            }
        }
        $lngRemovableKB = [int64]0
        foreach ($objElement in $arrRemovable) { $lngRemovableKB += [int64]$objElement.ContentSize }
        $intRemovableMB = [math]::Round($lngRemovableKB / 1024)
        if ($arrRemovable.Count -eq 0) {
            return [pscustomobject]@{
                Status = 'Healthy'
                Message = 'The cache holds no content that can be removed.'
            }
        }
        if ($Settings.WhatIf) {
            return [pscustomobject]@{
                Status = 'Issue'
                Message = ('What if: delete {0} cache items ({1} MB) that are not marked to persist. Items in use are skipped.' -f $arrRemovable.Count, $intRemovableMB)
            }
        }
        $intDeleted = 0
        $listFailed = New-Object -TypeName 'System.Collections.Generic.List[string]'
        foreach ($objElement in $arrRemovable) {
            try {
                $objCache.DeleteCacheElement([string]$objElement.CacheElementID)
                $intDeleted++
            } catch {
                $listFailed.Add([string]$objElement.ContentId)
            }
        }
        # Read the cache again: DeleteCacheElement skips items in use without an error.
        $arrLeft = @($objResource.GetCacheInfo().GetCacheElements() | Where-Object -FilterScript { -not ($_.ContentFlags -band 0x200) })
        $lngLeftKB = [int64]0
        foreach ($objElement in $arrLeft) { $lngLeftKB += [int64]$objElement.ContentSize }
        $intLeftMB = [math]::Round($lngLeftKB / 1024)
        $strMessage = ('Asked the client to delete {0} items ({1} MB). {2} removable items ({3} MB) are left (in use or downloading).' -f $intDeleted, $intRemovableMB, $arrLeft.Count, $intLeftMB)
        if ($listFailed.Count -gt 0) {
            return [pscustomobject]@{
                Status = 'RepairFailed'
                Message = ('{0} The client refused {1} items: {2}' -f $strMessage, $listFailed.Count, ($listFailed -join ', '))
            }
        }
        [pscustomobject]@{
            Status = 'Repaired'
            Message = $strMessage
            DeletedCount = $intDeleted
            LeftCount = $arrLeft.Count
            LeftMB = $intLeftMB
        }
    }
}
