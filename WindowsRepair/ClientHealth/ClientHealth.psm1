#Requires -Version 5.1
<#
.SYNOPSIS
    Shared code of the client health tool: targets, check definitions, the scan, the
    repair and the reports. Invoke-ClientHealth.ps1 (command line) and
    Start-ClientHealthGui.ps1 (window) use it.

.DESCRIPTION
    The checks are files in the Checks folder, read each time a scan starts. A file that
    you add there adds a check (and a column in the by-computer view); a file that you
    remove drops it. Three file types:

      <name>.ps1        A script that follows the common WindowsRepair contract, put there
                        as it is. It is read, not run, to make the definition (see
                        Get-ClientHealthDropInDefinition).
      <name>.psd1       A definition that names a script anywhere (Script, relative to the
                        Checks folder) and its CheckParameters and RepairParameters. Use it
                        for a script that stays in its own folder, or to set the name,
                        description and parameters of a drop-in script (same base name).
      <name>.check.ps1  A definition with a Test and a Repair script block. The module runs
                        them on each target with Invoke-Command, or on this computer.

    The README in this folder describes the contract.

.NOTES
    Runs on Windows PowerShell 5.1 and PowerShell 7. No module outside Windows is
    necessary. The ActiveDirectory module is used when it is installed; else ADSI.
#>

Set-StrictMode -Version 2.0

$script:ModuleRoot = $PSScriptRoot
$script:DefaultCheckPath = Join-Path -Path $PSScriptRoot -ChildPath 'Checks'

# Severity order for one exit code over many rows. The scripts use the same order.
$script:SeverityOrder = @(2, 4, 3, 1, 3010, 0)

# Status names of the rows. The window colors the rows by these names.
$script:StatusFromExitCode = @{
    0 = 'Healthy'
    1 = 'Issue'
    2 = 'Error'
    3 = 'NotRun'
    4 = 'Unreachable'
    3010 = 'RebootRequired'
}
$script:ExitCodeFromStatus = @{
    Healthy = 0
    Repaired = 0
    Issue = 1
    Available = 1
    Error = 2
    RepairFailed = 2
    NotRun = 3
    Unreachable = 4
    RebootRequired = 3010
}

# Script status values that mean that nothing was wrong, so a repair run that returns
# them changed nothing.
$script:UnchangedScriptStatus = @('Healthy', 'Clean', 'NoRebootPending')

#region Helpers

function Write-ClientHealthStep {
    # Writes the progress text to the state hashtable of the window, or to the console.
    param(
        [hashtable]$State,
        [string]$Text
    )
    if ($null -ne $State) {
        $State['Step'] = $Text
        if ($State.ContainsKey('Log') -and ($null -ne $State['Log'])) {
            [void]$State['Log'].Add(('{0}  {1}' -f (Get-Date).ToString('HH:mm:ss'), $Text))
        }
    }
    Write-Verbose -Message $Text
}

function Test-ClientHealthCancel {
    param([hashtable]$State)
    return (($null -ne $State) -and $State.ContainsKey('Cancel') -and [bool]$State['Cancel'])
}

function ConvertTo-LdapFilterValue {
    # Escapes a value for an LDAP filter (RFC 4515).
    param([string]$Value)
    $sb = New-Object -TypeName 'System.Text.StringBuilder'
    foreach ($ch in $Value.ToCharArray()) {
        switch ($ch) {
            '\' { [void]$sb.Append('\5c') }
            '*' { [void]$sb.Append('\2a') }
            '(' { [void]$sb.Append('\28') }
            ')' { [void]$sb.Append('\29') }
            ([char]0) { [void]$sb.Append('\00') }
            default { [void]$sb.Append($ch) }
        }
    }
    $sb.ToString()
}

function Get-ClientHealthExitCode {
    <#
    .SYNOPSIS
        Returns the exit code with the highest severity for a set of result rows.
    #>
    [CmdletBinding()]
    [OutputType([int])]
    param([object[]]$Result)
    $arrCode = @($Result | Where-Object -FilterScript { $null -ne $_ } | ForEach-Object -Process { [int]$_.ExitCode })
    if ($arrCode.Count -eq 0) {
        return 0
    }
    foreach ($intCode in $script:SeverityOrder) {
        if ($arrCode -contains $intCode) {
            return $intCode
        }
    }
    return 2
}

function Get-ClientHealthValue {
    # Reads a property that may be missing (strict mode throws on a missing property).
    param(
        [object]$InputObject,
        [string]$Name
    )
    if (($null -ne $InputObject) -and ($null -ne $InputObject.PSObject.Properties[$Name])) {
        return $InputObject.$Name
    }
    return $null
}

function Test-ClientHealthLocalName {
    # True when the name is this computer (short name, own FQDN, localhost or a dot).
    param([string]$Name)
    if ([string]::IsNullOrWhiteSpace($Name)) {
        return $true
    }
    $strName = $Name.Trim().ToLowerInvariant()
    if (@('.', 'localhost', '127.0.0.1', '::1') -contains $strName) {
        return $true
    }
    $objIp = [System.Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties()
    $listOwn = @($env:COMPUTERNAME, $objIp.HostName)
    if (-not [string]::IsNullOrEmpty($objIp.DomainName)) {
        $listOwn += ('{0}.{1}' -f $objIp.HostName, $objIp.DomainName)
    }
    return ($listOwn -contains $strName.TrimEnd('.'))
}

#endregion

#region Check definitions

function Get-ClientHealthDropInDefinition {
    <#
    .SYNOPSIS
        Makes a check definition for a script that was put in the Checks folder with no
        definition file. The script is read, not run.

    .DESCRIPTION
        The script must follow the common contract of the WindowsRepair scripts: it takes
        -ComputerName, -Credential and -ThrottleLimit (or runs only on this computer when
        it has no -ComputerName), and returns one object for each computer with
        ComputerName, Status, ExitCode and Message.

        Id and Name: the file name without the number prefix ("60-Repair-Foo.ps1" gives
        "Repair-Foo"). Description: the .SYNOPSIS of the script.
        Check run: with -ReportOnly when the script has it, else with -WhatIf when the
        script supports it, else with no parameter (a read-only script).
        Repair: with no parameter, only when the script has -ReportOnly or supports
        -WhatIf. A read-only script has no repair.
    #>
    param([System.IO.FileInfo]$File)
    $objCommand = Get-Command -Name $File.FullName -CommandType 'ExternalScript' -ErrorAction Stop
    $hashParam = $objCommand.Parameters
    if ($null -eq $hashParam) {
        throw 'The script has errors and cannot be read.'
    }
    $strId = ($File.BaseName -replace '^\d+[-_ ]+', '')
    $strDescription = ''
    try {
        $objHelp = Get-Help -Name $File.FullName -ErrorAction Stop
        if (($null -ne $objHelp) -and ($objHelp -isnot [string])) {
            $strDescription = ([string]$objHelp.Synopsis).Trim()
            if ($strDescription -like ('*{0}*' -f $File.Name)) {
                $strDescription = ''
            }
        }
    } catch {
        $strDescription = ''
    }
    $boolReportOnly = $hashParam.ContainsKey('ReportOnly')
    $boolWhatIf = $hashParam.ContainsKey('WhatIf')
    $hashCheck = @{}
    $hashRepair = $null
    $strRepair = ''
    if ($boolReportOnly) {
        $hashCheck = @{ ReportOnly = $true }
        $hashRepair = @{}
        $strRepair = ('Run {0} without -ReportOnly.' -f $File.Name)
    } elseif ($boolWhatIf) {
        $hashCheck = @{ WhatIf = $true }
        $hashRepair = @{}
        $strRepair = ('Run {0}.' -f $File.Name)
    }
    return @{
        Id = $strId
        Name = $strId
        Description = $strDescription
        Kind = 'Script'
        Script = $File.Name
        Default = $true
        DetectsProblems = $true
        CheckParameters = $hashCheck
        RepairParameters = $hashRepair
        RepairDescription = $strRepair
        RemoteCapable = $hashParam.ContainsKey('ComputerName')
    }
}

function Get-ClientHealthCheck {
    <#
    .SYNOPSIS
        Reads the check definitions.

    .PARAMETER Path
        Folder with the definition files. Default: the Checks folder of the module.

    .PARAMETER Id
        Return only these checks. Wildcards are allowed. 'All' returns every check, with
        the on-demand actions.

    .PARAMETER IncludeOnDemand
        Also return the checks with Default = $false (on-demand actions) when -Id is not
        given.
    #>
    [CmdletBinding()]
    param(
        [string]$Path = $script:DefaultCheckPath,
        [string[]]$Id,
        [switch]$IncludeOnDemand
    )

    $listCheck = New-Object -TypeName 'System.Collections.Generic.List[object]'
    $arrFile = @(Get-ChildItem -LiteralPath $Path -File -ErrorAction Stop |
            Where-Object -FilterScript { (@('.psd1', '.ps1') -contains $_.Extension.ToLowerInvariant()) -and ($_.Name -notlike '*.Tests.ps1') } |
            Sort-Object -Property 'Name')

    $hashPsd1Base = @{}
    foreach ($objFile in $arrFile) {
        if ($objFile.Extension -ieq '.psd1') {
            $hashPsd1Base[$objFile.BaseName.ToLowerInvariant()] = $true
        }
    }

    foreach ($objFile in $arrFile) {
        try {
            if ($objFile.Extension -ieq '.psd1') {
                $hashDef = Import-PowerShellDataFile -LiteralPath $objFile.FullName
            } elseif ($objFile.Name -like '*.check.ps1') {
                $hashDef = & $objFile.FullName
            } elseif ($hashPsd1Base.ContainsKey($objFile.BaseName.ToLowerInvariant())) {
                # A .psd1 with the same name describes this script.
                continue
            } else {
                $hashDef = Get-ClientHealthDropInDefinition -File $objFile
            }
        } catch {
            Write-Warning -Message ('Check definition {0} did not load: {1}' -f $objFile.Name, $_.Exception.Message)
            continue
        }
        if (-not ($hashDef -is [hashtable]) -or [string]::IsNullOrEmpty([string]$hashDef['Id'])) {
            Write-Warning -Message ('Check definition {0} has no Id. It is not used.' -f $objFile.Name)
            continue
        }

        $strKind = [string]$hashDef['Kind']
        if ([string]::IsNullOrEmpty($strKind)) {
            $strKind = 'Script'
        }
        $strScript = ''
        $boolAvailable = $true
        $strUnavailable = ''
        if ($strKind -eq 'Script') {
            $strRelative = [string]$hashDef['Script']
            $strScript = [System.IO.Path]::GetFullPath((Join-Path -Path $objFile.DirectoryName -ChildPath $strRelative))
            if (-not (Test-Path -LiteralPath $strScript -PathType Leaf)) {
                $boolAvailable = $false
                $strUnavailable = ('The script {0} is not there.' -f $strScript)
            }
        } elseif ($strKind -eq 'ScriptBlock') {
            if (-not ($hashDef['Test'] -is [scriptblock])) {
                $boolAvailable = $false
                $strUnavailable = 'The definition has no Test script block.'
            }
        } else {
            Write-Warning -Message ('Check definition {0} has an unknown Kind "{1}". It is not used.' -f $objFile.Name, $strKind)
            continue
        }

        # Read the script parameters (the script is not run) to know if it takes -WhatIf.
        $boolSupportsWhatIf = $true
        if (($strKind -eq 'Script') -and $boolAvailable) {
            try {
                $objCommand = Get-Command -Name $strScript -CommandType 'ExternalScript' -ErrorAction Stop
                $boolSupportsWhatIf = ($null -ne $objCommand.Parameters) -and $objCommand.Parameters.ContainsKey('WhatIf')
            } catch {
                $boolSupportsWhatIf = $false
            }
        }

        $boolCanRepair = $false
        if ($strKind -eq 'Script') {
            $boolCanRepair = ($null -ne $hashDef['RepairParameters'])
        } else {
            $boolCanRepair = ($hashDef['Repair'] -is [scriptblock])
        }

        $hashCheckParam = @{}
        if ($hashDef['CheckParameters'] -is [hashtable]) {
            $hashCheckParam = $hashDef['CheckParameters']
        }
        $hashRepairParam = $null
        if ($hashDef['RepairParameters'] -is [hashtable]) {
            $hashRepairParam = $hashDef['RepairParameters']
        }
        $hashSettings = @{}
        if ($hashDef['Settings'] -is [hashtable]) {
            $hashSettings = $hashDef['Settings']
        }

        if (@($listCheck | Where-Object -FilterScript { $_.Id -eq [string]$hashDef['Id'] }).Count -gt 0) {
            Write-Warning -Message ('Check definition {0} has the Id "{1}", which another file already uses. It is not used.' -f $objFile.Name, $hashDef['Id'])
            continue
        }

        $boolDefault = $true
        if ($hashDef.ContainsKey('Default')) {
            $boolDefault = [bool]$hashDef['Default']
        }
        $boolDetects = $true
        if ($hashDef.ContainsKey('DetectsProblems')) {
            $boolDetects = [bool]$hashDef['DetectsProblems']
        }

        $listCheck.Add([pscustomobject][ordered]@{
                PSTypeName = 'ClientHealth.Check'
                Id = [string]$hashDef['Id']
                Name = [string]$hashDef['Name']
                # The short heading of the column in the window.
                ColumnTitle = $(if ($hashDef['ColumnTitle']) { [string]$hashDef['ColumnTitle'] } else { [string]$hashDef['Name'] })
                Description = [string]$hashDef['Description']
                Kind = $strKind
                Default = $boolDefault
                DetectsProblems = $boolDetects
                CanRepair = $boolCanRepair
                RepairDescription = [string]$hashDef['RepairDescription']
                ManualAction = [string]$hashDef['ManualAction']
                Script = $strScript
                CheckParameters = $hashCheckParam
                RepairParameters = $hashRepairParam
                Settings = $hashSettings
                RemoteCapable = (-not $hashDef.ContainsKey('RemoteCapable')) -or [bool]$hashDef['RemoteCapable']
                SupportsWhatIf = $boolSupportsWhatIf
                Test = $hashDef['Test']
                Repair = $hashDef['Repair']
                Available = $boolAvailable
                UnavailableReason = $strUnavailable
                DefinitionFile = $objFile.FullName
            })
    }

    if ($PSBoundParameters.ContainsKey('Id') -and ($Id.Count -gt 0)) {
        if ($Id -contains 'All') {
            return $listCheck.ToArray()
        }
        $listOut = New-Object -TypeName 'System.Collections.Generic.List[object]'
        foreach ($strPattern in $Id) {
            $arrMatch = @($listCheck | Where-Object -FilterScript { $_.Id -like $strPattern })
            if ($arrMatch.Count -eq 0) {
                Write-Warning -Message ('No check has the Id "{0}". Get-ClientHealthCheck lists them.' -f $strPattern)
            }
            foreach ($objMatch in $arrMatch) {
                if (-not $listOut.Contains($objMatch)) {
                    $listOut.Add($objMatch)
                }
            }
        }
        return $listOut.ToArray()
    }
    if ($IncludeOnDemand) {
        return $listCheck.ToArray()
    }
    return @($listCheck | Where-Object -FilterScript { $_.Default })
}

#endregion

#region Targets

function Get-ClientHealthNameFromFile {
    # Reads computer names from a text file (one name in each line, # starts a comment)
    # or from a CSV file with a Name, ComputerName, DNSHostName or FQDN column.
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw ('The list file {0} is not there.' -f $Path)
    }
    if ([System.IO.Path]::GetExtension($Path) -ieq '.csv') {
        $arrRow = @(Import-Csv -LiteralPath $Path)
        if ($arrRow.Count -eq 0) {
            return @()
        }
        $arrProperty = @($arrRow[0].PSObject.Properties.Name)
        $strColumn = $null
        foreach ($strCandidate in @('DNSHostName', 'FQDN', 'ComputerName', 'Name', 'Computer', 'HostName')) {
            $strFound = $arrProperty | Where-Object -FilterScript { $_ -ieq $strCandidate } | Select-Object -First 1
            if ($null -ne $strFound) {
                $strColumn = $strFound
                break
            }
        }
        if ($null -eq $strColumn) {
            throw ('The CSV file {0} has no column DNSHostName, FQDN, ComputerName, Name, Computer or HostName.' -f $Path)
        }
        return @($arrRow | ForEach-Object -Process { [string]$_.$strColumn })
    }
    $listName = New-Object -TypeName 'System.Collections.Generic.List[string]'
    foreach ($strLine in (Get-Content -LiteralPath $Path)) {
        $strText = ($strLine -replace '#.*$', '').Trim()
        if ($strText.Length -eq 0) {
            continue
        }
        # A line can hold more than one name, separated by commas, semicolons or spaces.
        foreach ($strPart in ($strText -split '[,;\s]+')) {
            if ($strPart.Length -gt 0) {
                $listName.Add($strPart)
            }
        }
    }
    return $listName.ToArray()
}

function Get-ClientHealthAdRoot {
    # Returns a DirectoryEntry for a path, with the alternate credential when one is given.
    param(
        [string]$Path,
        [System.Management.Automation.PSCredential]$Credential
    )
    if ($null -ne $Credential) {
        return (New-Object -TypeName 'System.DirectoryServices.DirectoryEntry' -ArgumentList @($Path, $Credential.UserName, $Credential.GetNetworkCredential().Password))
    }
    return (New-Object -TypeName 'System.DirectoryServices.DirectoryEntry' -ArgumentList @($Path))
}

function Get-ClientHealthAdPrefix {
    param([string]$Server)
    if ([string]::IsNullOrWhiteSpace($Server)) {
        return 'LDAP://'
    }
    return ('LDAP://{0}/' -f $Server.Trim())
}

function Get-ClientHealthAdDomainRoot {
    # Returns LDAP://[server/]<default naming context> from RootDSE.
    param(
        [string]$Server,
        [System.Management.Automation.PSCredential]$Credential
    )
    $strPrefix = Get-ClientHealthAdPrefix -Server $Server
    $objRootDse = Get-ClientHealthAdRoot -Path ($strPrefix + 'RootDSE') -Credential $Credential
    try {
        $strDn = [string]$objRootDse.Properties['defaultNamingContext'].Value
    } finally {
        $objRootDse.Dispose()
    }
    if ([string]::IsNullOrEmpty($strDn)) {
        throw 'The domain could not be read from RootDSE. Give -Server.'
    }
    return ($strPrefix + $strDn)
}

function Find-ClientHealthAdsi {
    # Runs one LDAP search with ADSI and returns the result objects.
    param(
        [string]$SearchRoot,
        [string]$Filter,
        [string]$Scope = 'Subtree',
        [string[]]$Property,
        [System.Management.Automation.PSCredential]$Credential
    )
    $objRoot = Get-ClientHealthAdRoot -Path $SearchRoot -Credential $Credential
    $objSearcher = New-Object -TypeName 'System.DirectoryServices.DirectorySearcher' -ArgumentList @($objRoot)
    $objSearcher.Filter = $Filter
    $objSearcher.PageSize = 1000
    $objSearcher.SearchScope = [System.DirectoryServices.SearchScope]$Scope
    foreach ($strProperty in $Property) {
        [void]$objSearcher.PropertiesToLoad.Add($strProperty)
    }
    try {
        $colResult = $objSearcher.FindAll()
        foreach ($objResult in $colResult) {
            $objResult
        }
        $colResult.Dispose()
    } finally {
        $objSearcher.Dispose()
        $objRoot.Dispose()
    }
}

function Get-ClientHealthAdsiValue {
    param($Result, [string]$Name)
    $colValue = $Result.Properties[$Name.ToLowerInvariant()]
    if (($null -eq $colValue) -or ($colValue.Count -eq 0)) {
        return $null
    }
    return $colValue[0]
}

function Get-ClientHealthAdComputer {
    <#
    .SYNOPSIS
        Reads computer names from an AD group (nested groups included) or an OU.

    .DESCRIPTION
        Uses the ActiveDirectory module when it is installed, else ADSI. Both run the same
        LDAP filter. The group search uses the in-chain rule
        (1.2.840.113556.1.4.1941), so nested groups are included, and the primary group
        ID, so "Domain Computers" works. Disabled computer accounts are left out unless
        -IncludeDisabled is set.
    #>
    [CmdletBinding()]
    param(
        [string]$Group,
        [string]$SearchBase,
        [ValidateSet('Subtree', 'OneLevel', 'Base')]
        [string]$SearchScope = 'Subtree',
        [string]$Server,
        [System.Management.Automation.PSCredential]$Credential,
        [switch]$IncludeDisabled,
        [ValidateSet('Auto', 'Module', 'Adsi')]
        [string]$Method = 'Auto'
    )

    $boolModule = $false
    if ($Method -ne 'Adsi') {
        $boolModule = ($null -ne (Get-Module -ListAvailable -Name 'ActiveDirectory' -ErrorAction SilentlyContinue))
        if ($Method -eq 'Module' -and -not $boolModule) {
            throw 'The ActiveDirectory module is not installed. Use -ADMethod Adsi or Auto.'
        }
    }
    $strEnabledFilter = '(!(userAccountControl:1.2.840.113556.1.4.803:=2))'
    if ($IncludeDisabled) {
        $strEnabledFilter = ''
    }

    $hashAdCommon = @{}
    if (-not [string]::IsNullOrWhiteSpace($Server)) {
        $hashAdCommon['Server'] = $Server
    }
    if ($null -ne $Credential) {
        $hashAdCommon['Credential'] = $Credential
    }

    $strSearchRoot = ''
    $strScope = $SearchScope
    $strMemberFilter = ''

    if (-not [string]::IsNullOrWhiteSpace($Group)) {
        # Find the group: a distinguished name, or a sAMAccountName or name.
        $strGroupDn = $null
        $intToken = $null
        if ($boolModule) {
            Import-Module -Name 'ActiveDirectory' -ErrorAction Stop -Verbose:$false
            $objGroup = Get-ADGroup -Identity $Group -Properties 'primaryGroupToken' @hashAdCommon -ErrorAction Stop
            $strGroupDn = $objGroup.DistinguishedName
            $intToken = $objGroup.primaryGroupToken
        } else {
            $strPrefix = Get-ClientHealthAdPrefix -Server $Server
            if ($Group -match '^(CN|OU)=') {
                $strFilter = ('(&(objectCategory=group)(distinguishedName={0}))' -f (ConvertTo-LdapFilterValue -Value $Group))
            } else {
                $strValue = ConvertTo-LdapFilterValue -Value $Group
                $strFilter = ('(&(objectCategory=group)(|(sAMAccountName={0})(cn={0})(name={0})))' -f $strValue)
            }
            $strDomainRoot = Get-ClientHealthAdDomainRoot -Server $Server -Credential $Credential
            $arrGroup = @(Find-ClientHealthAdsi -SearchRoot $strDomainRoot -Filter $strFilter -Property @('distinguishedName') -Credential $Credential)
            if ($arrGroup.Count -eq 0) {
                throw ('The AD group "{0}" was not found.' -f $Group)
            }
            if ($arrGroup.Count -gt 1) {
                throw ('More than one AD group matches "{0}". Give the distinguished name.' -f $Group)
            }
            $strGroupDn = [string](Get-ClientHealthAdsiValue -Result $arrGroup[0] -Name 'distinguishedName')
            $objEntry = Get-ClientHealthAdRoot -Path ($strPrefix + $strGroupDn) -Credential $Credential
            try {
                $objEntry.RefreshCache(@('primaryGroupToken'))
                $intToken = $objEntry.Properties['primaryGroupToken'].Value
            } finally {
                $objEntry.Dispose()
            }
        }
        $strDnValue = ConvertTo-LdapFilterValue -Value $strGroupDn
        if ($null -ne $intToken) {
            $strMemberFilter = ('(|(memberOf:1.2.840.113556.1.4.1941:={0})(primaryGroupID={1}))' -f $strDnValue, $intToken)
        } else {
            $strMemberFilter = ('(memberOf:1.2.840.113556.1.4.1941:={0})' -f $strDnValue)
        }
        $strScope = 'Subtree'
    } elseif (-not [string]::IsNullOrWhiteSpace($SearchBase)) {
        $strSearchRoot = $SearchBase
    } else {
        throw 'Give -Group or -SearchBase.'
    }

    $strFilter = ('(&(objectCategory=computer){0}{1})' -f $strMemberFilter, $strEnabledFilter)
    $listName = New-Object -TypeName 'System.Collections.Generic.List[string]'

    if ($boolModule) {
        Import-Module -Name 'ActiveDirectory' -ErrorAction Stop -Verbose:$false
        $hashQuery = @{
            LDAPFilter = $strFilter
            Properties = @('DNSHostName')
            ErrorAction = 'Stop'
        }
        if (-not [string]::IsNullOrEmpty($strSearchRoot)) {
            $hashQuery['SearchBase'] = $strSearchRoot
            $hashQuery['SearchScope'] = $strScope
        }
        foreach ($objComputer in @(Get-ADComputer @hashQuery @hashAdCommon)) {
            if (-not [string]::IsNullOrEmpty([string]$objComputer.DNSHostName)) {
                $listName.Add([string]$objComputer.DNSHostName)
            } else {
                $listName.Add([string]$objComputer.Name)
            }
        }
    } else {
        $strPrefix = Get-ClientHealthAdPrefix -Server $Server
        if (-not [string]::IsNullOrEmpty($strSearchRoot)) {
            $strRoot = $strPrefix + $strSearchRoot
        } else {
            $strRoot = Get-ClientHealthAdDomainRoot -Server $Server -Credential $Credential
        }
        foreach ($objResult in @(Find-ClientHealthAdsi -SearchRoot $strRoot -Filter $strFilter -Scope $strScope -Property @('name', 'dNSHostName') -Credential $Credential)) {
            $strDns = [string](Get-ClientHealthAdsiValue -Result $objResult -Name 'dNSHostName')
            if (-not [string]::IsNullOrEmpty($strDns)) {
                $listName.Add($strDns)
            } else {
                $listName.Add([string](Get-ClientHealthAdsiValue -Result $objResult -Name 'name'))
            }
        }
    }
    return $listName.ToArray()
}

function Resolve-ClientHealthTarget {
    <#
    .SYNOPSIS
        Builds the list of target computers from names, a list file, an AD group and an
        OU. All sources that are given are added together. Duplicate names are removed
        (a short name counts as one computer with its FQDN when exactly one FQDN in the
        list has that short name; the FQDN is kept).

    .OUTPUTS
        String names. An empty result means "this computer".
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [string[]]$ComputerName,
        [string]$ListPath,
        [string]$ADGroup,
        [string]$SearchBase,
        [ValidateSet('Subtree', 'OneLevel')]
        [string]$SearchScope = 'Subtree',
        [string]$Server,
        [System.Management.Automation.PSCredential]$Credential,
        [switch]$IncludeDisabled,
        [ValidateSet('Auto', 'Module', 'Adsi')]
        [string]$ADMethod = 'Auto'
    )

    $listRaw = New-Object -TypeName 'System.Collections.Generic.List[string]'
    foreach ($strName in @($ComputerName)) {
        if (-not [string]::IsNullOrWhiteSpace($strName)) {
            foreach ($strPart in ($strName -split '[,;\s]+')) {
                if ($strPart.Length -gt 0) {
                    $listRaw.Add($strPart)
                }
            }
        }
    }
    if (-not [string]::IsNullOrWhiteSpace($ListPath)) {
        foreach ($strName in @(Get-ClientHealthNameFromFile -Path $ListPath)) {
            $listRaw.Add($strName)
        }
    }
    $hashAd = @{
        Server = $Server
        Credential = $Credential
        IncludeDisabled = $IncludeDisabled
        Method = $ADMethod
    }
    if (-not [string]::IsNullOrWhiteSpace($ADGroup)) {
        foreach ($strName in @(Get-ClientHealthAdComputer -Group $ADGroup @hashAd)) {
            $listRaw.Add($strName)
        }
    }
    if (-not [string]::IsNullOrWhiteSpace($SearchBase)) {
        foreach ($strName in @(Get-ClientHealthAdComputer -SearchBase $SearchBase -SearchScope $SearchScope @hashAd)) {
            $listRaw.Add($strName)
        }
    }

    # One entry for each name. A short name joins an FQDN only when one FQDN matches it.
    $listName = New-Object -TypeName 'System.Collections.Generic.List[string]'
    $hashFqdn = @{}
    foreach ($strRaw in $listRaw) {
        $strName = $strRaw.Trim().TrimStart('\').TrimEnd('.')
        if (($strName.Length -eq 0) -or ($listName -contains $strName)) {
            continue
        }
        $listName.Add($strName)
        if ($strName.Contains('.') -and ($strName -notmatch '^\d{1,3}(\.\d{1,3}){3}$')) {
            $strShort = $strName.Split('.')[0]
            $hashFqdn[$strShort] = @($hashFqdn[$strShort] | Where-Object -FilterScript { $_ }) + $strName
        }
    }
    $listTarget = New-Object -TypeName 'System.Collections.Generic.List[string]'
    foreach ($strName in $listName) {
        if ($hashFqdn.ContainsKey($strName) -and ($hashFqdn[$strName].Count -eq 1)) {
            $strName = $hashFqdn[$strName][0]
        }
        if ($listTarget -notcontains $strName) {
            $listTarget.Add($strName)
        }
    }
    return @($listTarget)
}

#endregion

#region Results

function New-ClientHealthResult {
    <#
    .SYNOPSIS
        Makes one result row (one computer and one check).
    #>
    [CmdletBinding()]
    param(
        [string]$ComputerName,
        [object]$Check,
        [string]$CheckId,
        [string]$CheckName,
        [ValidateSet('Check', 'Repair', 'WhatIf')]
        [string]$Mode = 'Check',
        [string]$Status,
        [int]$ExitCode,
        [string]$Finding,
        [string]$ScriptStatus = '',
        [string]$LogPath = '',
        [object]$Detail,
        [bool]$Local = $false
    )
    $strId = $CheckId
    $strName = $CheckName
    $strProposed = ''
    $boolCanRepair = $false
    if ($null -ne $Check) {
        $strId = $Check.Id
        $strName = $Check.Name
        if (@('Issue', 'Available') -contains $Status) {
            if ($Check.CanRepair) {
                $strProposed = $Check.RepairDescription
                $boolCanRepair = $true
            } elseif (-not [string]::IsNullOrEmpty($Check.ManualAction)) {
                $strProposed = ('Manual: {0}' -f $Check.ManualAction)
            }
        }
    }
    # A ScriptBlock check can say that its finding has no automatic repair.
    if ($boolCanRepair -and ($null -ne $Detail) -and ($null -ne $Detail.PSObject.Properties['CanRepair']) -and (-not [bool]$Detail.CanRepair)) {
        $boolCanRepair = $false
        $strProposed = ''
    }
    # A dry run changes nothing, so its rows can still be repaired.
    if ($Mode -eq 'Repair') {
        $boolCanRepair = $false
        $strProposed = ''
    }
    [pscustomobject][ordered]@{
        PSTypeName = 'ClientHealth.Result'
        ComputerName = $ComputerName
        CheckId = $strId
        Check = $strName
        Status = $Status
        Finding = $Finding
        ProposedFix = $strProposed
        CanRepair = $boolCanRepair
        Mode = $Mode
        ExitCode = $ExitCode
        ScriptStatus = $ScriptStatus
        LogPath = $LogPath
        Time = (Get-Date)
        Local = $Local
        Detail = $Detail
    }
}

function ConvertTo-ClientHealthStatus {
    # Maps a script exit code to a row status.
    param(
        [int]$ExitCode,
        [string]$Mode,
        [string]$ScriptStatus,
        [bool]$DetectsProblems = $true
    )
    if ($Mode -eq 'Check') {
        if (($ExitCode -eq 1) -and -not $DetectsProblems) {
            return 'Available'
        }
        if ($script:StatusFromExitCode.ContainsKey($ExitCode)) {
            return $script:StatusFromExitCode[$ExitCode]
        }
        return 'Error'
    }
    if ($Mode -eq 'WhatIf') {
        switch ($ExitCode) {
            0 { return 'Healthy' }
            1 { return 'Issue' }
            2 { return 'Error' }
            3 { return 'NotRun' }
            4 { return 'Unreachable' }
            default { return 'Error' }
        }
    }
    switch ($ExitCode) {
        0 {
            if ($script:UnchangedScriptStatus -contains $ScriptStatus) {
                return 'Healthy'
            }
            return 'Repaired'
        }
        1 { return 'Issue' }
        2 { return 'RepairFailed' }
        3 { return 'NotRun' }
        4 { return 'Unreachable' }
        3010 { return 'RebootRequired' }
        default { return 'RepairFailed' }
    }
}


function ConvertTo-ClientHealthMatrix {
    <#
    .SYNOPSIS
        Turns the rows into one row for each computer with one column for each check
        (the check Id), the value being the status. The last row of a computer and check
        counts, so a check after a repair replaces the scan result.

    .DESCRIPTION
        The columns come from the rows and from -Check, in the order of the check files.
        A check file that you add to the Checks folder adds a column; a file that you
        remove drops it. A computer that a check did not run on has an empty cell.

    .OUTPUTS
        PSCustomObject with ComputerName, Worst (the most severe status of the row) and one
        property for each check Id.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [object[]]$Result,
        [object[]]$Check
    )
    $arrRow = @($Result | Where-Object -FilterScript { $null -ne $_ })
    $listColumn = New-Object -TypeName 'System.Collections.Generic.List[string]'
    if (@($arrRow | Where-Object -FilterScript { $_.CheckId -eq 'Connection' }).Count -gt 0) {
        $listColumn.Add('Connection')
    }
    foreach ($objCheck in @($Check)) {
        if (($null -ne $objCheck) -and -not $listColumn.Contains($objCheck.Id)) {
            $listColumn.Add($objCheck.Id)
        }
    }
    foreach ($objRow in $arrRow) {
        if (-not $listColumn.Contains([string]$objRow.CheckId)) {
            $listColumn.Add([string]$objRow.CheckId)
        }
    }
    $hashCell = @{}
    $listComputer = New-Object -TypeName 'System.Collections.Generic.List[string]'
    foreach ($objRow in $arrRow) {
        $strComputer = [string]$objRow.ComputerName
        if ($listComputer -notcontains $strComputer) {
            $listComputer.Add($strComputer)
        }
        $hashCell[('{0}|{1}' -f $strComputer, $objRow.CheckId)] = $objRow
    }
    foreach ($strComputer in ($listComputer | Sort-Object)) {
        $hashOut = [ordered]@{ ComputerName = $strComputer; Worst = '' }
        $listCode = New-Object -TypeName 'System.Collections.Generic.List[object]'
        foreach ($strColumn in $listColumn) {
            $strKey = ('{0}|{1}' -f $strComputer, $strColumn)
            if ($hashCell.ContainsKey($strKey)) {
                $hashOut[$strColumn] = [string]$hashCell[$strKey].Status
                $listCode.Add($hashCell[$strKey])
            } else {
                $hashOut[$strColumn] = ''
            }
        }
        $intWorst = Get-ClientHealthExitCode -Result $listCode.ToArray()
        $strWorst = 'Healthy'
        if ($script:StatusFromExitCode.ContainsKey($intWorst)) {
            $strWorst = $script:StatusFromExitCode[$intWorst]
        }
        $hashOut['Worst'] = $strWorst
        [pscustomobject]$hashOut
    }
}

#endregion

#region Runs

function Test-ClientHealthConnection {
    <#
    .SYNOPSIS
        Opens one WinRM run on every target at the same time. Returns one object for each
        target with Reachable, Message and IsAdmin.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string[]]$ComputerName,
        [System.Management.Automation.PSCredential]$Credential,
        [int]$ThrottleLimit = 32
    )
    $hashInvoke = @{
        ComputerName = $ComputerName
        ThrottleLimit = $ThrottleLimit
        ErrorAction = 'SilentlyContinue'
        ErrorVariable = 'arrConnectError'
        ScriptBlock = {
            $objIdentity = [Security.Principal.WindowsIdentity]::GetCurrent()
            $objPrincipal = New-Object -TypeName 'Security.Principal.WindowsPrincipal' -ArgumentList @($objIdentity)
            [pscustomobject]@{
                Name = $env:COMPUTERNAME
                IsAdmin = $objPrincipal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
                PSVersion = $PSVersionTable.PSVersion.ToString()
            }
        }
    }
    if ($null -ne $Credential) {
        $hashInvoke['Credential'] = $Credential
    }
    $arrConnectError = @()
    $arrAnswer = @(Invoke-Command @hashInvoke)
    $hashError = @{}
    foreach ($objError in @($arrConnectError)) {
        $strTarget = ''
        if ($null -ne $objError.TargetObject) {
            $strTarget = [string]$objError.TargetObject
        }
        if ([string]::IsNullOrEmpty($strTarget) -and ($null -ne $objError.Exception) -and ($objError.Exception.PSObject.Properties['ComputerName'])) {
            $strTarget = [string]$objError.Exception.ComputerName
        }
        if (-not [string]::IsNullOrEmpty($strTarget)) {
            $hashError[$strTarget.ToLowerInvariant()] = $objError.Exception.Message
        }
    }
    foreach ($strName in $ComputerName) {
        $objAnswer = $arrAnswer | Where-Object -FilterScript { $_.PSComputerName -eq $strName } | Select-Object -First 1
        if ($null -ne $objAnswer) {
            [pscustomobject]@{
                ComputerName = $strName
                Reachable = $true
                IsAdmin = [bool]$objAnswer.IsAdmin
                PSVersion = [string]$objAnswer.PSVersion
                Message = ''
            }
        } else {
            $strMessage = 'WinRM did not answer.'
            if ($hashError.ContainsKey($strName.ToLowerInvariant())) {
                $strMessage = $hashError[$strName.ToLowerInvariant()]
            }
            [pscustomobject]@{
                ComputerName = $strName
                Reachable = $false
                IsAdmin = $false
                PSVersion = ''
                Message = $strMessage
            }
        }
    }
}

function Merge-ClientHealthParameter {
    # Adds the per-check values of -CheckParameter to a copy of a parameter hashtable.
    param(
        [hashtable]$Base,
        [hashtable]$Override,
        [string]$CheckId
    )
    $hashOut = @{}
    if ($null -ne $Base) {
        foreach ($strKey in $Base.Keys) {
            $hashOut[$strKey] = $Base[$strKey]
        }
    }
    if (($null -ne $Override) -and $Override.ContainsKey($CheckId) -and ($Override[$CheckId] -is [hashtable])) {
        $hashCheck = $Override[$CheckId]
        foreach ($strKey in $hashCheck.Keys) {
            $hashOut[$strKey] = $hashCheck[$strKey]
        }
    }
    return $hashOut
}

function Invoke-ClientHealthCheckRun {
    # Runs one check (scan, WhatIf or repair) on a set of computers. Returns result rows.
    param(
        [Parameter(Mandatory = $true)]
        [object]$Check,
        [string[]]$ComputerName,
        [ValidateSet('Check', 'Repair', 'WhatIf')]
        [string]$Mode = 'Check',
        [System.Management.Automation.PSCredential]$Credential,
        [int]$ThrottleLimit = 32,
        [hashtable]$CheckParameter
    )
    $boolLocal = ($ComputerName.Count -eq 0)
    $arrTarget = @($ComputerName)
    if ($boolLocal) {
        $arrTarget = @($env:COMPUTERNAME)
    }

    if (-not $Check.Available) {
        foreach ($strName in $arrTarget) {
            New-ClientHealthResult -ComputerName $strName -Check $Check -Mode $Mode -Status 'NotRun' -ExitCode 3 -Finding $Check.UnavailableReason -Local $boolLocal
        }
        return
    }
    if (($Mode -ne 'Check') -and -not $Check.CanRepair) {
        foreach ($strName in $arrTarget) {
            New-ClientHealthResult -ComputerName $strName -Check $Check -Mode $Mode -Status 'NotRun' -ExitCode 3 -Finding 'This check has no automatic repair.' -Local $boolLocal
        }
        return
    }

    if (($Check.Kind -eq 'Script') -and (-not $boolLocal) -and (-not $Check.RemoteCapable)) {
        foreach ($strName in $arrTarget) {
            New-ClientHealthResult -ComputerName $strName -Check $Check -Mode $Mode -Status 'NotRun' -ExitCode 3 `
                -Finding 'This script has no -ComputerName parameter. It runs only on this computer.' -Local $boolLocal
        }
        return
    }

    if ($Check.Kind -eq 'Script') {
        if ($Mode -eq 'Check') {
            $hashParam = Merge-ClientHealthParameter -Base $Check.CheckParameters -Override $CheckParameter -CheckId $Check.Id
        } else {
            $hashParam = Merge-ClientHealthParameter -Base $Check.RepairParameters -Override $CheckParameter -CheckId $Check.Id
            if ($Mode -eq 'WhatIf') {
                if ($Check.SupportsWhatIf) {
                    $hashParam['WhatIf'] = $true
                } else {
                    # No -WhatIf on this script: a dry run is the check run.
                    $hashParam = Merge-ClientHealthParameter -Base $Check.CheckParameters -Override $CheckParameter -CheckId $Check.Id
                }
            }
        }
        if (-not $boolLocal) {
            $hashParam['ComputerName'] = $arrTarget
            $hashParam['ThrottleLimit'] = $ThrottleLimit
            if ($null -ne $Credential) {
                $hashParam['Credential'] = $Credential
            }
        }
        $arrOutput = @()
        $strFailure = ''
        try {
            # The check script is not written for the strict mode of this module.
            $arrOutput = @(& { Set-StrictMode -Off; & $Check.Script @hashParam } 2>$null | Where-Object -FilterScript {
                    ($null -ne $_) -and ($null -ne $_.PSObject.Properties['ComputerName']) -and ($null -ne $_.PSObject.Properties['ExitCode'])
                })
        } catch {
            $strFailure = $_.Exception.Message
        }
        foreach ($strName in $arrTarget) {
            $objRow = $null
            if ($boolLocal) {
                $objRow = $arrOutput | Select-Object -First 1
            } else {
                $objRow = $arrOutput | Where-Object -FilterScript { [string]$_.ComputerName -eq $strName } | Select-Object -First 1
            }
            if ($null -eq $objRow) {
                $strMessage = 'The script returned no result for this computer.'
                if (-not [string]::IsNullOrEmpty($strFailure)) {
                    $strMessage = ('The script stopped: {0}' -f $strFailure)
                }
                New-ClientHealthResult -ComputerName $strName -Check $Check -Mode $Mode -Status 'Error' -ExitCode 2 -Finding $strMessage -Local $boolLocal
                continue
            }
            $intCode = [int]$objRow.ExitCode
            $strScriptStatus = [string](Get-ClientHealthValue -InputObject $objRow -Name 'Status')
            $strStatus = ConvertTo-ClientHealthStatus -ExitCode $intCode -Mode $Mode -ScriptStatus $strScriptStatus -DetectsProblems $Check.DetectsProblems
            $strLog = [string](Get-ClientHealthValue -InputObject $objRow -Name 'LogPath')
            New-ClientHealthResult -ComputerName $strName -Check $Check -Mode $Mode -Status $strStatus -ExitCode $intCode `
                -Finding ([string](Get-ClientHealthValue -InputObject $objRow -Name 'Message')) -ScriptStatus $strScriptStatus -LogPath $strLog -Detail $objRow -Local $boolLocal
        }
        return
    }

    # ScriptBlock kind.
    $hashSettings = Merge-ClientHealthParameter -Base $Check.Settings -Override $CheckParameter -CheckId $Check.Id
    $hashSettings['WhatIf'] = ($Mode -eq 'WhatIf')
    $sbRun = $Check.Test
    if ($Mode -ne 'Check') {
        $sbRun = $Check.Repair
    }
    $listAnswer = New-Object -TypeName 'System.Collections.Generic.List[object]'
    $hashError = @{}
    if ($boolLocal) {
        try {
            $objAnswer = & $sbRun $hashSettings | Select-Object -Last 1
            if ($null -ne $objAnswer) {
                $objAnswer | Add-Member -NotePropertyName 'PSComputerName' -NotePropertyValue $env:COMPUTERNAME -Force
                $listAnswer.Add($objAnswer)
            }
        } catch {
            $hashError[$env:COMPUTERNAME.ToLowerInvariant()] = $_.Exception.Message
        }
    } else {
        $hashInvoke = @{
            ComputerName = $arrTarget
            ScriptBlock = $sbRun
            ArgumentList = @(, $hashSettings)
            ThrottleLimit = $ThrottleLimit
            ErrorAction = 'SilentlyContinue'
            ErrorVariable = 'arrRunError'
        }
        if ($null -ne $Credential) {
            $hashInvoke['Credential'] = $Credential
        }
        $arrRunError = @()
        foreach ($objAnswer in @(Invoke-Command @hashInvoke)) {
            $listAnswer.Add($objAnswer)
        }
        foreach ($objError in @($arrRunError)) {
            $strTarget = [string]$objError.TargetObject
            if (($null -ne $objError.PSObject.Properties['OriginInfo']) -and ($null -ne $objError.OriginInfo)) {
                $strTarget = [string]$objError.OriginInfo.PSComputerName
            }
            if (-not [string]::IsNullOrEmpty($strTarget)) {
                $hashError[$strTarget.ToLowerInvariant()] = $objError.Exception.Message
            }
        }
    }
    foreach ($strName in $arrTarget) {
        $objAnswer = $listAnswer | Where-Object -FilterScript { [string](Get-ClientHealthValue -InputObject $_ -Name 'PSComputerName') -eq $strName } | Select-Object -Last 1
        if ($null -eq $objAnswer) {
            $strMessage = 'The check returned no result.'
            if ($hashError.ContainsKey($strName.ToLowerInvariant())) {
                $strMessage = $hashError[$strName.ToLowerInvariant()]
            }
            New-ClientHealthResult -ComputerName $strName -Check $Check -Mode $Mode -Status 'Error' -ExitCode 2 -Finding $strMessage -Local $boolLocal
            continue
        }
        $strStatus = [string](Get-ClientHealthValue -InputObject $objAnswer -Name 'Status')
        if ([string]::IsNullOrEmpty($strStatus) -or -not $script:ExitCodeFromStatus.ContainsKey($strStatus)) {
            $strStatus = 'Error'
        }
        if (($Mode -eq 'Check') -and ($strStatus -eq 'Issue') -and -not $Check.DetectsProblems) {
            $strStatus = 'Available'
        }
        New-ClientHealthResult -ComputerName $strName -Check $Check -Mode $Mode -Status $strStatus -ExitCode $script:ExitCodeFromStatus[$strStatus] `
            -Finding ([string](Get-ClientHealthValue -InputObject $objAnswer -Name 'Message')) -ScriptStatus ([string](Get-ClientHealthValue -InputObject $objAnswer -Name 'Status')) -Detail $objAnswer -Local $boolLocal
    }
}

function Invoke-ClientHealthScan {
    <#
    .SYNOPSIS
        Runs the checks in check mode (no change) on the targets and returns one row for
        each computer and check.

    .DESCRIPTION
        With targets, the scan first opens one WinRM run on all targets at the same time.
        A computer that does not answer gets one Unreachable row (check "Connection") and
        no other check runs on it. Then each check runs on the computers that answered. A
        Script check fans out itself with -ThrottleLimit; a ScriptBlock check fans out
        with Invoke-Command.

        With no targets, the checks run on this computer. This is the form for a
        ConfigMgr script or package under SYSTEM.

    .PARAMETER State
        A synchronized hashtable from the window. The scan writes Step and Log to it and
        stops before the next check when Cancel is true.
    #>
    [CmdletBinding()]
    param(
        [string[]]$ComputerName,
        [object[]]$Check,
        [System.Management.Automation.PSCredential]$Credential,
        [int]$ThrottleLimit = 32,
        [hashtable]$CheckParameter,
        [hashtable]$State
    )
    if (($null -eq $Check) -or ($Check.Count -eq 0)) {
        $Check = @(Get-ClientHealthCheck)
    }
    $arrTarget = @($ComputerName | Where-Object -FilterScript { -not [string]::IsNullOrWhiteSpace($_) })
    $boolLocal = ($arrTarget.Count -eq 0)
    # A list with only this computer runs locally, so it works under SYSTEM with no WinRM.
    if ((-not $boolLocal) -and ($arrTarget.Count -eq 1) -and (Test-ClientHealthLocalName -Name $arrTarget[0]) -and ($null -eq $Credential)) {
        $arrTarget = @()
        $boolLocal = $true
    }

    $arrReady = @()
    if (-not $boolLocal) {
        Write-ClientHealthStep -State $State -Text ('Connection test on {0} computer(s).' -f $arrTarget.Count)
        foreach ($objConnection in @(Test-ClientHealthConnection -ComputerName $arrTarget -Credential $Credential -ThrottleLimit $ThrottleLimit)) {
            if ($objConnection.Reachable) {
                $arrReady += $objConnection.ComputerName
                if (-not $objConnection.IsAdmin) {
                    New-ClientHealthResult -ComputerName $objConnection.ComputerName -CheckId 'Connection' -CheckName 'Connection' -Status 'Issue' -ExitCode 1 `
                        -Finding 'The account is not an administrator on this computer. Most checks return NotRun.' -Detail $objConnection
                }
            } else {
                New-ClientHealthResult -ComputerName $objConnection.ComputerName -CheckId 'Connection' -CheckName 'Connection' -Status 'Unreachable' -ExitCode 4 `
                    -Finding $objConnection.Message -Detail $objConnection
            }
        }
        Write-ClientHealthStep -State $State -Text ('{0} of {1} computer(s) answered.' -f $arrReady.Count, $arrTarget.Count)
        if ($arrReady.Count -eq 0) {
            return
        }
    }

    $intIndex = 0
    foreach ($objCheck in $Check) {
        $intIndex++
        if (Test-ClientHealthCancel -State $State) {
            Write-ClientHealthStep -State $State -Text 'Cancelled. The checks that did not run have no rows.'
            return
        }
        Write-ClientHealthStep -State $State -Text ('Check {0} of {1}: {2}' -f $intIndex, $Check.Count, $objCheck.Name)
        Write-Progress -Activity 'Client health scan' -Status $objCheck.Name -PercentComplete ([int](100 * ($intIndex - 1) / $Check.Count))
        Invoke-ClientHealthCheckRun -Check $objCheck -ComputerName $arrReady -Mode 'Check' -Credential $Credential -ThrottleLimit $ThrottleLimit -CheckParameter $CheckParameter
    }
    Write-Progress -Activity 'Client health scan' -Completed
    Write-ClientHealthStep -State $State -Text 'Scan complete.'
}

function Invoke-ClientHealthRepair {
    <#
    .SYNOPSIS
        Runs the repair of each selected row. Rows that cannot be repaired are skipped.

    .DESCRIPTION
        Groups the rows by check, then runs each check's repair once on all of its
        computers. Returns new rows with Mode Repair, or Mode WhatIf with -WhatIf (the
        scripts then report what they would change).
    #>
    [CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'High')]
    param(
        [Parameter(Mandatory = $true)]
        [object[]]$Result,
        [object[]]$Check,
        [System.Management.Automation.PSCredential]$Credential,
        [int]$ThrottleLimit = 32,
        [hashtable]$CheckParameter,
        [hashtable]$State
    )
    if (($null -eq $Check) -or ($Check.Count -eq 0)) {
        $Check = @(Get-ClientHealthCheck -Id 'All')
    }
    $arrRepair = @($Result | Where-Object -FilterScript { ($null -ne $_) -and $_.CanRepair })
    if ($arrRepair.Count -eq 0) {
        Write-ClientHealthStep -State $State -Text 'No selected row has an automatic repair.'
        return
    }
    $boolWhatIf = [bool]$WhatIfPreference
    $strMode = 'Repair'
    if ($boolWhatIf) {
        $strMode = 'WhatIf'
    }
    foreach ($objGroup in @($arrRepair | Group-Object -Property 'CheckId')) {
        if (Test-ClientHealthCancel -State $State) {
            Write-ClientHealthStep -State $State -Text 'Cancelled. The repairs that did not start have no rows.'
            return
        }
        $objCheck = $Check | Where-Object -FilterScript { $_.Id -eq $objGroup.Name } | Select-Object -First 1
        if ($null -eq $objCheck) {
            Write-Warning -Message ('The check {0} is not loaded. Its rows are skipped.' -f $objGroup.Name)
            continue
        }
        $arrRows = @($objGroup.Group)
        $boolLocal = (@($arrRows | Where-Object -FilterScript { $_.Local }).Count -gt 0)
        $arrName = @()
        if (-not $boolLocal) {
            $arrName = @($arrRows | ForEach-Object -Process { $_.ComputerName } | Select-Object -Unique)
        }
        $strTargetText = 'this computer'
        if (-not $boolLocal) {
            $strTargetText = ('{0} computer(s): {1}' -f $arrName.Count, ($arrName -join ', '))
        }
        $strAction = $objCheck.RepairDescription
        if ($boolWhatIf -or $PSCmdlet.ShouldProcess($strTargetText, ('{0}: {1}' -f $objCheck.Name, $strAction))) {
            Write-ClientHealthStep -State $State -Text ('{0} on {1}' -f $objCheck.Name, $strTargetText)
            Invoke-ClientHealthCheckRun -Check $objCheck -ComputerName $arrName -Mode $strMode -Credential $Credential -ThrottleLimit $ThrottleLimit -CheckParameter $CheckParameter
        }
    }
    Write-ClientHealthStep -State $State -Text 'Repair complete.'
}

#endregion

#region Reports

function ConvertTo-ClientHealthFlatRow {
    # A row for CSV and HTML: no Detail object, Detail as compact JSON.
    param([object]$Row)
    $strDetail = ''
    if ($null -ne $Row.Detail) {
        try {
            $strDetail = ($Row.Detail | Select-Object -Property * -ExcludeProperty 'PSComputerName', 'RunspaceId', 'PSShowComputerName' | ConvertTo-Json -Depth 4 -Compress)
        } catch {
            $strDetail = ''
        }
    }
    [pscustomobject][ordered]@{
        ComputerName = $Row.ComputerName
        CheckId = $Row.CheckId
        Check = $Row.Check
        Status = $Row.Status
        Finding = $Row.Finding
        ProposedFix = $Row.ProposedFix
        CanRepair = $Row.CanRepair
        Mode = $Row.Mode
        ExitCode = $Row.ExitCode
        ScriptStatus = $Row.ScriptStatus
        LogPath = $Row.LogPath
        Time = ([datetime]$Row.Time).ToString('yyyy-MM-dd HH:mm:ss')
        Detail = $strDetail
    }
}

function Export-ClientHealthReport {
    <#
    .SYNOPSIS
        Writes the rows to CSV, HTML or JSON files.

    .PARAMETER Path
        A folder, or a file path. With a folder, the file names are
        ClientHealth-<yyyyMMdd-HHmmss>.<ext>. With a file path, its extension is replaced
        for each format.

    .OUTPUTS
        The paths of the written files.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)]
        [object[]]$Result,
        [Parameter(Mandatory = $true)]
        [string]$Path,
        [ValidateSet('Csv', 'Html', 'Json')]
        [string[]]$Format = @('Csv', 'Html'),
        [string]$Title = 'Client health report',
        [object[]]$Check
    )
    # The report is written also in a -WhatIf run: it records what the run found.
    $WhatIfPreference = $false
    $arrRow = @($Result | Where-Object -FilterScript { $null -ne $_ })
    $strBase = $Path
    if ((Test-Path -LiteralPath $Path -PathType Container) -or [string]::IsNullOrEmpty([System.IO.Path]::GetExtension($Path))) {
        if (-not (Test-Path -LiteralPath $Path)) {
            [void](New-Item -Path $Path -ItemType Directory -Force)
        }
        $strBase = Join-Path -Path $Path -ChildPath ('ClientHealth-{0}' -f (Get-Date).ToString('yyyyMMdd-HHmmss'))
    } else {
        $strFolder = Split-Path -Path $Path -Parent
        if ((-not [string]::IsNullOrEmpty($strFolder)) -and -not (Test-Path -LiteralPath $strFolder)) {
            [void](New-Item -Path $strFolder -ItemType Directory -Force)
        }
        $strBase = [System.IO.Path]::ChangeExtension($Path, $null).TrimEnd('.')
    }
    $arrFlat = @($arrRow | ForEach-Object -Process { ConvertTo-ClientHealthFlatRow -Row $_ })
    $arrMatrix = @(ConvertTo-ClientHealthMatrix -Result $arrRow -Check $Check)

    foreach ($strFormat in $Format) {
        $strFile = ('{0}.{1}' -f $strBase, $strFormat.ToLowerInvariant())
        switch ($strFormat) {
            'Csv' {
                $arrFlat | Export-Csv -LiteralPath $strFile -NoTypeInformation -Encoding UTF8
                if ($arrMatrix.Count -gt 0) {
                    $strMatrixFile = ('{0}-matrix.csv' -f $strBase)
                    $arrMatrix | Export-Csv -LiteralPath $strMatrixFile -NoTypeInformation -Encoding UTF8
                    $strMatrixFile
                }
            }
            'Json' {
                ConvertTo-Json -InputObject @($arrFlat) -Depth 4 | Set-Content -LiteralPath $strFile -Encoding UTF8
            }
            'Html' {
                ConvertTo-ClientHealthHtml -Row $arrFlat -Matrix $arrMatrix -Check $Check -Title $Title | Set-Content -LiteralPath $strFile -Encoding UTF8
            }
        }
        $strFile
    }
}

function ConvertTo-ClientHealthHtml {
    # A self-contained HTML page: a summary by status and by check, then the rows.
    param(
        [object[]]$Row,
        [object[]]$Matrix,
        [object[]]$Check,
        [string]$Title
    )
    $fnEncode = { param($Text) [System.Net.WebUtility]::HtmlEncode([string]$Text) }
    $sb = New-Object -TypeName 'System.Text.StringBuilder'
    [void]$sb.AppendLine('<!DOCTYPE html>')
    [void]$sb.AppendLine('<html lang="en"><head><meta charset="utf-8">')
    [void]$sb.AppendLine(('<title>{0}</title>' -f (& $fnEncode $Title)))
    [void]$sb.AppendLine('<style>')
    [void]$sb.AppendLine('body{font-family:Segoe UI,Arial,sans-serif;font-size:14px;color:#1b1b1b;margin:24px}')
    [void]$sb.AppendLine('table{border-collapse:collapse;margin-bottom:24px}th,td{border:1px solid #8a8a8a;padding:4px 8px;text-align:left;vertical-align:top}')
    [void]$sb.AppendLine('th{background:#e6e6e6}td.msg{max-width:640px}')
    [void]$sb.AppendLine('.Healthy,.Repaired{background:#e3f4e3}.Issue,.Available,.RebootRequired{background:#fff1cc}')
    [void]$sb.AppendLine('.Error,.RepairFailed,.Unreachable{background:#fbdcdc}.NotRun{background:#ececec}')
    [void]$sb.AppendLine('</style></head><body>')
    [void]$sb.AppendLine(('<h1>{0}</h1>' -f (& $fnEncode $Title)))
    $arrComputer = @($Row | ForEach-Object -Process { $_.ComputerName } | Select-Object -Unique)
    [void]$sb.AppendLine(('<p>Created {0}. {1} computer(s), {2} row(s).</p>' -f (Get-Date).ToString('yyyy-MM-dd HH:mm'), $arrComputer.Count, $Row.Count))

    if (@($Matrix).Count -gt 0) {
        # One row for each computer, one column for each check (the check files decide the columns).
        $arrColumn = @($Matrix[0].PSObject.Properties.Name | Where-Object -FilterScript { @('ComputerName', 'Worst') -notcontains $_ })
        [void]$sb.Append('<h2>By computer</h2><table><tr><th>Computer</th><th>Worst</th>')
        foreach ($strColumn in $arrColumn) {
            $strHeader = $strColumn
            $objCheck = @($Check) | Where-Object -FilterScript { ($null -ne $_) -and ($_.Id -eq $strColumn) } | Select-Object -First 1
            if ($null -ne $objCheck) {
                $strHeader = $objCheck.Name
            }
            [void]$sb.Append(('<th>{0}</th>' -f (& $fnEncode $strHeader)))
        }
        [void]$sb.AppendLine('</tr>')
        foreach ($objLine in $Matrix) {
            [void]$sb.Append(('<tr><td>{0}</td><td class="{1}">{1}</td>' -f (& $fnEncode $objLine.ComputerName), (& $fnEncode $objLine.Worst)))
            foreach ($strColumn in $arrColumn) {
                $strValue = [string]$objLine.$strColumn
                [void]$sb.Append(('<td class="{0}">{0}</td>' -f (& $fnEncode $strValue)))
            }
            [void]$sb.AppendLine('</tr>')
        }
        [void]$sb.AppendLine('</table>')
    }

    [void]$sb.AppendLine('<h2>Summary by status</h2><table><tr><th>Status</th><th>Rows</th></tr>')
    foreach ($objGroup in @($Row | Group-Object -Property 'Status' | Sort-Object -Property 'Count' -Descending)) {
        [void]$sb.AppendLine(('<tr class="{0}"><td>{0}</td><td>{1}</td></tr>' -f (& $fnEncode $objGroup.Name), $objGroup.Count))
    }
    [void]$sb.AppendLine('</table>')

    [void]$sb.AppendLine('<h2>Summary by check</h2><table><tr><th>Check</th><th>Healthy</th><th>Issue</th><th>Error or unreachable</th><th>Other</th></tr>')
    foreach ($objGroup in @($Row | Group-Object -Property 'Check')) {
        $intGood = @($objGroup.Group | Where-Object -FilterScript { @('Healthy', 'Repaired') -contains $_.Status }).Count
        $intIssue = @($objGroup.Group | Where-Object -FilterScript { @('Issue', 'Available', 'RebootRequired') -contains $_.Status }).Count
        $intBad = @($objGroup.Group | Where-Object -FilterScript { @('Error', 'RepairFailed', 'Unreachable') -contains $_.Status }).Count
        $intOther = $objGroup.Count - $intGood - $intIssue - $intBad
        [void]$sb.AppendLine(('<tr><td>{0}</td><td>{1}</td><td>{2}</td><td>{3}</td><td>{4}</td></tr>' -f (& $fnEncode $objGroup.Name), $intGood, $intIssue, $intBad, $intOther))
    }
    [void]$sb.AppendLine('</table>')

    [void]$sb.AppendLine('<h2>Rows</h2><table><tr><th>Computer</th><th>Check</th><th>Status</th><th>Finding</th><th>Proposed fix</th><th>Mode</th><th>Exit code</th><th>Log</th></tr>')
    foreach ($objRow in @($Row | Sort-Object -Property 'ComputerName', 'Check')) {
        [void]$sb.AppendLine(('<tr class="{2}"><td>{0}</td><td>{1}</td><td>{2}</td><td class="msg">{3}</td><td class="msg">{4}</td><td>{5}</td><td>{6}</td><td>{7}</td></tr>' -f `
                    (& $fnEncode $objRow.ComputerName), (& $fnEncode $objRow.Check), (& $fnEncode $objRow.Status), (& $fnEncode $objRow.Finding),
                (& $fnEncode $objRow.ProposedFix), (& $fnEncode $objRow.Mode), (& $fnEncode $objRow.ExitCode), (& $fnEncode $objRow.LogPath)))
    }
    [void]$sb.AppendLine('</table></body></html>')
    $sb.ToString()
}

function Get-ClientHealthDefaultReportPath {
    # %windir%\Logs\WindowsRepair\ClientHealth under SYSTEM, else Documents\ClientHealth.
    [CmdletBinding()]
    [OutputType([string])]
    param()
    $objIdentity = [Security.Principal.WindowsIdentity]::GetCurrent()
    if ($objIdentity.IsSystem) {
        return (Join-Path -Path $env:windir -ChildPath 'Logs\WindowsRepair\ClientHealth')
    }
    return (Join-Path -Path ([Environment]::GetFolderPath('MyDocuments')) -ChildPath 'ClientHealth')
}

#endregion

Export-ModuleMember -Function @(
    'Get-ClientHealthCheck',
    'Get-ClientHealthAdComputer',
    'Resolve-ClientHealthTarget',
    'Test-ClientHealthConnection',
    'Invoke-ClientHealthScan',
    'Invoke-ClientHealthRepair',
    'Invoke-ClientHealthCheckRun',
    'New-ClientHealthResult',
    'Export-ClientHealthReport',
    'ConvertTo-ClientHealthMatrix',
    'Get-ClientHealthExitCode',
    'Get-ClientHealthDefaultReportPath',
    'Get-ClientHealthNameFromFile'
)
