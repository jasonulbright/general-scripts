[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', '', Justification = 'The tested pipelines read these variables by name.')]
param()

. (Join-Path -Path $PSScriptRoot -ChildPath '../src/Fuse.ps1')
$ErrorActionPreference = 'Stop'

$people = 1..200 | ForEach-Object {
    [pscustomobject]@{ Id = $_; Name = "user$($_ % 17)"; Age = 18 + ($_ * 7 % 50); Score = ($_ * 3.5) % 100; Dept = @('eng','ops','hr','fin')[$_ % 4]; Tags = @('a','b') ; Note = $(if ($_ % 5 -eq 0) { $null } else { "n$_" }) }
}
$hashes = 1..50 | ForEach-Object { @{ Id = $_; Name = "h$_"; Age = $_ * 2 } }
$mixed = @(1, 2, 'three', 4.5, $null, 7)
$cased = 1..30 | ForEach-Object { [pscustomobject]@{ Id = $_; Dept = @('Eng','eng','OPS','ops','Hr')[$_ % 5] } }
$min = 30; $dept = 'eng'
# These names are also locals inside Invoke-Fused.
$n = 'caller-n'; $k = 'caller-k'; $i = 'caller-i'

$cases = @(
    @{ N='where gt';            D=$people; P='Where-Object { $_.Age -gt 30 }' }
    @{ N='where+foreach';       D=$people; P='Where-Object { $_.Age -gt 30 -and $_.Dept -eq "eng" } | ForEach-Object { $_.Name }' }
    @{ N='alias forms';         D=$people; P='? { $_.Age -ge 40 } | ForEach-Object { $_.Id }' }
    @{ N='caller vars';         D=$people; P='Where-Object { $_.Age -gt $min -and $_.Dept -eq $dept } | ForEach-Object { $_.Id }' }
    @{ N='arithmetic';          D=$people; P='ForEach-Object { $_.Age * 2 + $_.Id / 4 - 1 }' }
    @{ N='int div exact/not';   D=@(10,7,3,-9);  P='ForEach-Object { $_ / 3 }' }
    @{ N='modulo';              D=$people; P='Where-Object { $_.Id % 3 -eq 0 } | ForEach-Object { $_.Id }' }
    @{ N='first early stop';    D=$people; P='Where-Object { $_.Age -gt 20 } | Select-Object -First 5' }
    @{ N='skip+first';          D=$people; P='Select-Object -Skip 3 -First 4' }
    @{ N='first 0';             D=$people; P='Select-Object -First 0' }
    @{ N='select props';        D=$people; P='Where-Object { $_.Id -lt 5 } | Select-Object Id, Name' }
    @{ N='select -Property';    D=$people; P='Select-Object -First 3 -Property Id,Dept' }
    @{ N='expandproperty';      D=$people; P='Select-Object -First 4 -ExpandProperty Name' }
    @{ N='sort asc';            D=$people; P='Sort-Object Age | Select-Object -First 10 -Property Id,Age' }
    @{ N='sort desc multi';     D=$people; P='Sort-Object Dept,Age -Descending | Select-Object -First 10 -Property Id,Dept,Age' }
    @{ N='where after sort';    D=$people; P='Sort-Object Score | Where-Object { $_.Score -gt 50 } | Select-Object -First 5 -ExpandProperty Id' }
    @{ N='like';                D=$people; P='Where-Object { $_.Name -like "user1*" } | ForEach-Object { $_.Id }' }
    @{ N='match';               D=$people; P='Where-Object { $_.Name -match "^user(3|4)$" } | ForEach-Object { $_.Id }' }
    @{ N='in / contains';       D=$people; P='Where-Object { $_.Dept -in "eng","hr" } | Select-Object -First 6 -ExpandProperty Id' }
    @{ N='not / bang';          D=$people; P='Where-Object { -not ($_.Age -lt 30) -and !($_.Id -gt 50) } | ForEach-Object { $_.Id }' }
    @{ N='string methods';      D=$people; P='Where-Object { $_.Name.StartsWith("user1") } | ForEach-Object { $_.Name.ToUpper() } | Select-Object -First 5' }
    @{ N='null prop';           D=$people; P='Where-Object { $_.Note -eq $null } | ForEach-Object { $_.Id }' }
    @{ N='missing prop';        D=$people; P='ForEach-Object { $_.Nope }' }
    @{ N='hashtable input';     D=$hashes; P='Where-Object { $_.Age -gt 40 } | ForEach-Object { $_.Name }' }
    @{ N='mixed scalars';       D=$mixed;  P='Where-Object { $_ -gt 2 }' }
    @{ N='string plus';         D=$people; P='Select-Object -First 3 | ForEach-Object { $_.Name + "-" + $_.Id }' }
    @{ N='double compare';      D=$people; P='Where-Object { $_.Score -gt 90.5 } | ForEach-Object { $_.Id }' }
    @{ N='unary minus';         D=$people; P='Select-Object -First 3 | ForEach-Object { -$_.Id }' }
    @{ N='empty input';         D=@();     P='Where-Object { $_ -gt 1 } | ForEach-Object { $_ }' }
    @{ N='single result';       D=$people; P='Where-Object { $_.Id -eq 7 }' }
    # these must FALL BACK (not fused) but still be correct:
    @{ N='prop: mixed layouts'; D=@(1..40 | ForEach-Object { if ($_ % 2) { [pscustomobject]@{ A = $_; B = "b$_" } } else { [pscustomobject]@{ B = "b$_"; C = 1; A = $_ } } }); P='ForEach-Object { "$($_.A)-$($_.B)" }' }
    @{ N='prop: script property'; D=@(1..20 | ForEach-Object { $o = [pscustomobject]@{ A = $_ }; $o | Add-Member -MemberType ScriptProperty -Name Z -Value { $this.A * 2 }; $o }); P='ForEach-Object { $_.Z }' }
    @{ N='prop: name case'; D=@(1..20 | ForEach-Object { [pscustomobject]@{ Id = $_ } }); P='Where-Object { $_.id -gt 10 } | ForEach-Object { $_.ID }' }
    @{ N='prop: added later'; D=@(1..20 | ForEach-Object { $o = [pscustomobject]@{ A = $_ }; if ($_ % 3 -eq 0) { $o | Add-Member -NotePropertyName Extra -NotePropertyValue "x$_" }; $o }); P='ForEach-Object { "$($_.A)$($_.Extra)" }' }
    @{ N='fallback: multi-stmt';D=$people; P='ForEach-Object { $x = $_.Id; $x * 2 } | Select-Object -First 3'; Expect='stock' }
    @{ N='fallback: Group {sb}';D=$people; P='Group-Object { $_.Age -gt 40 } | ForEach-Object { $_.Name }'; Expect='stock' }
    @{ N='fallback: here-string';D=$people; P="Select-Object -First 2 | ForEach-Object { @`"`nid=`$(`$_.Id)`n`"@ }"; Expect='stock' }
    @{ N='fallback: -CaseSensitive'; D=$people; P='Group-Object Dept -CaseSensitive | ForEach-Object { $_.Name }'; Expect='stock' }
    @{ N='fallback: Measure -Line'; D=$people; P='Measure-Object -Line'; Expect='stock' }

    # ---- interpolated strings ----
    @{ N='interp basic';        D=$people; P='Select-Object -First 3 | ForEach-Object { "id=$($_.Id)" }' }
    @{ N='interp multi';        D=$people; P='Where-Object { $_.Id -lt 6 } | ForEach-Object { "$($_.Name)-$($_.Age)/$($_.Dept)!" }' }
    @{ N='interp scalar $_';    D=@(1,2.5,'x',$true); P='ForEach-Object { "v=$_" }' }
    @{ N='interp escapes';      D=$people; P='Select-Object -First 2 | ForEach-Object { "a`tb`n`$$($_.Id) ""q"" end" }' }
    @{ N='interp double/null';  D=$people; P='Select-Object -First 6 | ForEach-Object { "s=$($_.Score) n=[$($_.Note)]" }' }
    @{ N='interp expr inside';  D=$people; P='Select-Object -First 3 | ForEach-Object { "next=$($_.Id + 1) up=$($_.Name.ToUpper())" }' }
    @{ N='interp array joined'; D=$people; P='Select-Object -First 2 | ForEach-Object { "tags=$($_.Tags)" }' }
    @{ N='interp in where';     D=$people; P='Where-Object { "$($_.Dept)-$($_.Id)" -like "eng-1*" } | ForEach-Object { $_.Id }' }
    @{ N='interp caller var';   D=$people; P='Select-Object -First 2 | ForEach-Object { "$dept/$($_.Id)" }' }
    @{ N='interp "$_.Id" bails';D=$people; P='Select-Object -First 2 | ForEach-Object { "$_.Id" }'; Expect='runtime-bail' }

    # ---- Group-Object ----
    @{ N='group basic';         D=$people; P='Group-Object Dept' }
    @{ N='group -> foreach';    D=$people; P='Group-Object Dept | ForEach-Object { $_.Name + ":" + $_.Count }' }
    @{ N='group mixed case';    D=$cased;  P='Group-Object Dept | ForEach-Object { "$($_.Name)=$($_.Count)" }' }
    @{ N='group multi-prop';    D=$people; P='Group-Object Dept,Age | Select-Object -First 5' }
    @{ N='group -NoElement';    D=$people; P='Group-Object Dept -NoElement' }
    @{ N='group+sort+select';   D=$people; P='Group-Object Name | Sort-Object Count -Descending | Select-Object -First 4 -Property Name,Count' }
    @{ N='group .Group.Count';  D=$people; P='Group-Object Dept | ForEach-Object { $_.Group.Count }' }
    @{ N='group int key';       D=$people; P='Where-Object { $_.Id -lt 60 } | Group-Object Age | Select-Object -First 6 -Property Name,Count' }
    @{ N='group bool key';      D=@(1..9 | ForEach-Object { [pscustomobject]@{ Id=$_; Even=($_ % 2 -eq 0) } }); P='Group-Object Even | ForEach-Object { "$($_.Name)=$($_.Count)" }' }
    @{ N='group after filter';  D=$people; P='Where-Object { $_.Age -gt 40 } | Group-Object Dept | Where-Object { $_.Count -gt 20 } | ForEach-Object { $_.Name }' }
    @{ N='group hashtables';    D=$hashes; P='Group-Object Name | Select-Object -First 3 -Property Name,Count' }
    @{ N='group null key bails';D=$people; P='Group-Object Note | Select-Object -First 3 -Property Name,Count'; Expect='runtime-bail' }
    @{ N='group mixed keys';    D=@([pscustomobject]@{K=1},[pscustomobject]@{K='1'},[pscustomobject]@{K=2}); P='Group-Object K'; Expect='runtime-bail' }

    # ---- Measure-Object ----
    @{ N='measure count';       D=$people; P='Measure-Object' }
    @{ N='measure all stats';   D=$people; P='Measure-Object -Property Score -Sum -Average -Maximum -Minimum' }
    @{ N='measure int sum';     D=$people; P='Measure-Object -Property Id -Sum' }
    @{ N='measure positional';  D=$people; P='Measure-Object Age -Maximum -Minimum' }
    @{ N='measure -Property only'; D=$people; P='Measure-Object -Property Age' }
    @{ N='measure scalars';     D=@(3,1,2);   P='Measure-Object -Sum -Maximum -Average' }
    @{ N='measure after filter';D=$people; P='Where-Object { $_.Dept -eq "eng" } | Measure-Object -Property Score -Average' }
    @{ N='measure -> foreach';  D=$people; P='Where-Object { $_.Age -gt 40 } | Measure-Object | ForEach-Object { "n=$($_.Count)" }' }
    @{ N='measure .Sum access'; D=$people; P='Measure-Object -Property Age -Sum | ForEach-Object { $_.Sum / $_.Count }' }
    @{ N='measure empty count'; D=@();     P='Measure-Object' }
    @{ N='measure empty -Sum';  D=@();     P='Measure-Object -Sum'; Expect='runtime-bail' }
    @{ N='measure non-numeric'; D=$people; P='Measure-Object -Property Name -Sum'; Expect='runtime-bail' }
    @{ N='group -> measure';    D=$people; P='Group-Object Dept | Measure-Object -Property Count -Sum' }
    @{ N='full report';         D=$people; P='Where-Object { $_.Age -gt 25 } | Group-Object Dept | Sort-Object Count -Descending | ForEach-Object { "$($_.Name): $($_.Count)" }' }
    @{ N='fallback: array out'; D=$people; P='Select-Object -First 2 | ForEach-Object { $_.Tags }'; Expect='runtime-bail' }

    # ---- regression cases ----
    @{ N='first then filter';   D=$people; P='Select-Object -First 5 | Where-Object { $_.Id -gt 100 } | ForEach-Object { $_.Id }' }
    @{ N='first, filter, first'; D=$people; P='Select-Object -First 9 | Where-Object { $_.Id -gt 5 } | Select-Object -First 2 | ForEach-Object { $_.Id }' }
    @{ N='switch:$false';       D=$people; P='Sort-Object Id -Descending:$false | Select-Object -First 3 -ExpandProperty Id'; Expect='stock' }
    @{ N='literal case a';      D=$people; P='Select-Object -First 1 | ForEach-Object { $_.Name + "a" }' }
    @{ N='literal case A';      D=$people; P='Select-Object -First 1 | ForEach-Object { $_.Name + "A" }' }
    @{ N='bail keeps caller $n'; D=@($people[0]); P='ForEach-Object { "$($_.Tags) $n $k $i $(1.5 % 2)" }'; Expect='runtime-bail' }
    @{ N='measure null items';  D=@(1, $null, 3); P='Measure-Object'; Expect='runtime-bail' }
    @{ N='expand missing';      D=$people; P='Select-Object -First 2 -ExpandProperty Nope'; Expect='runtime-bail' }
    @{ N='declared name case';  D=$people; P='Select-Object -First 2 -Property id,NAME' }
    @{ N='scalar .Count';       D=$people; P='Select-Object -First 2 | ForEach-Object { $_.Count }'; Expect='runtime-bail' }
    @{ N='null .Length';        D=$people; P='Where-Object { $_.Note.Length -eq 0 } | ForEach-Object { $_.Id }'; Expect='runtime-bail' }
    @{ N='double keys, 17 digits'; D=@(1..60 | ForEach-Object { [pscustomobject]@{ K = ($_ * 3.7) % 100 } }); P='Group-Object K | Select-Object -Property Name,Count' }
    @{ N='AutomationNull value'; D=@(1..6 | ForEach-Object { [pscustomobject]@{ Id = $_; Note = $(if ($_ % 2) { "n$_" }) } }); P='Where-Object { $_.Note -notmatch "zz" } | ForEach-Object { $_.Id }'; Expect='runtime-bail' }
    @{ N='fallback: div by 0';  D=@(1,0,2); P='ForEach-Object { 10 / $_ }'; Expect='runtime-bail' }
)

# Compare values (JSON) plus the PowerShell type name. GroupInfo is rebuilt as a PSObject carrying
# the GroupInfo type name, so psobject.TypeNames[0] (not GetType()) is what is compared.
function Norm($x) { ($x | ForEach-Object { if ($null -eq $_) { '<null>' } else { ($_ | ConvertTo-Json -Compress -Depth 4 -WarningAction SilentlyContinue) + '|' + $_.psobject.TypeNames[0] } }) -join "`n" }

$fail = 0
$fusionAvailable = $PSVersionTable.PSVersion.Major -ge 7
foreach ($c in $cases) {
    $stockErr = $null; $fusedErr = $null; $stock = $null; $fused = $null
    # Stock `Select-Object -First n` prepends a "Selected.*" type name to the first INPUT object (a side
    # effect on its input). Reset inputs so cases don't contaminate each other.
    $reset = { foreach ($o in $c.D) { if ($null -ne $o) { while ($o.psobject.TypeNames[0] -like 'Selected.*') { $o.psobject.TypeNames.RemoveAt(0) } } } }
    & $reset
    try { $stock = Invoke-Fused -InputObject $c.D -Pipeline $c.P -ForceStock } catch { $stockErr = $_.Exception.Message }
    & $reset
    $plan = Get-FusedPlan $c.P
    try { $fused = Invoke-Fused -InputObject $c.D -Pipeline $c.P } catch { $fusedErr = $_.Exception.Message }
    $same = ($stockErr -eq $fusedErr) -and ((Norm $stock) -ceq (Norm $fused))
    $mode = if ($plan.Type) { 'FUSED ' } else { 'stock ' }
    $ok = $same
    if ($c.Expect -eq 'stock' -and $plan.Type) { $ok = $false }
    if (-not $c.Expect -and -not $plan.Type -and $fusionAvailable) { $ok = $false }
    $tag = if ($ok) { 'PASS' } else { $fail++; 'FAIL' }
    '{0} {1} {2,-22} {3}' -f $tag, $mode, $c.N, $(if (-not $plan.Type) { "($($plan.Reason))" } else { '' })
    if (-not $same) {
        $a = "$(Norm $stock) $stockErr"; $b = "$(Norm $fused) $fusedErr"
        "   stock : $($a.Substring(0, [Math]::Min(300, $a.Length)))"; "   fused : $($b.Substring(0, [Math]::Min(300, $b.Length)))"
    }
    elseif (-not $ok -and -not $plan.Type -and -not $c.Expect -and $fusionAvailable) { "   (expected fusion, got: $($plan.Reason))" }
}
# Caller variables with the name of a local of Invoke-Fused must keep the value of the caller on the stock path.
$regressionCount = 0
$plan = 5; $vars = 7; $Pipeline = 'x'; $resolved = 1; $InputObject = 2; $Variables = 3
$regressionText = 'Where-Object { $_.Id -gt $plan } | ForEach-Object { [int]$_.Id + $vars + $Pipeline.Length + $resolved + $InputObject + $Variables } | Select-Object -First 5'
$expected = $people | Where-Object { $_.Id -gt $plan } | ForEach-Object { [int]$_.Id + $vars + $Pipeline.Length + $resolved + $InputObject + $Variables } | Select-Object -First 5
foreach ($regressionForce in $false, $true) {
    $regressionCount++
    $got = if ($regressionForce) { Invoke-Fused -InputObject $people -Pipeline $regressionText -ForceStock } else { Invoke-Fused -InputObject $people -Pipeline $regressionText }
    $regressionOk = ((Norm $got) -ceq (Norm $expected))
    $regressionTag = if ($regressionOk) { 'PASS' } else { $fail++; 'FAIL' }
    '{0} stock  caller variable names (ForceStock={1})' -f $regressionTag, $regressionForce
}
''
"failures: $fail of $($cases.Count + $regressionCount)"
exit $fail
