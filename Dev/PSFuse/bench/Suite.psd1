@{
    # Family pipelines. Each one runs at every size of the "families" sections. Large = $true adds the 1M size.
    # Tiny = $true adds the 1, 10 and 100 object sizes. OneShot = $true adds the cold one-shot section.
    # Memory = $true adds the memory section. OwnInput = $true gives each engine its own new input, because
    # the stock pipeline changes the type names of its input objects.
    Pipelines = @(
        @{ Name = 'filter-1cond'; Family = 'Filter'; Tiny = $true; Large = $true; Text = 'Where-Object { $_.Age -gt 40 }' }
        @{ Name = 'filter-3cond'; Family = 'Filter'; Text = 'Where-Object { $_.Age -gt 30 -and $_.Dept -eq "eng" -and $_.Score -lt 80 }' }
        @{ Name = 'filter-vars'; Family = 'Filter'; Text = 'Where-Object { $_.Age -gt $min -and $_.Dept -eq $dept }' }

        @{ Name = 'filter+property'; Family = 'Filter + project'; Tiny = $true; Large = $true; OneShot = $true; Memory = $true; Text = 'Where-Object { $_.Age -gt 40 -and $_.Dept -eq "eng" } | ForEach-Object { $_.Id }' }
        @{ Name = 'filter+select'; OwnInput = $true; Family = 'Filter + project'; Text = 'Where-Object { $_.Age -gt 40 } | Select-Object -Property Id, Name, Dept' }
        @{ Name = 'filter+filter+expand'; Family = 'Filter + project'; Text = 'Where-Object { $_.Age -gt 30 } | Where-Object { $_.Score -gt 50 } | Select-Object -ExpandProperty Name' }

        @{ Name = 'project-property'; Family = 'Project'; Tiny = $true; Text = 'ForEach-Object { $_.Id }' }
        @{ Name = 'select-3props'; OwnInput = $true; Family = 'Project'; Memory = $true; Text = 'Select-Object -Property Id, Name, Score' }
        @{ Name = 'select-expand'; Family = 'Project'; Text = 'Select-Object -ExpandProperty Name' }

        @{ Name = 'arith-short'; Family = 'Arithmetic'; Tiny = $true; Text = 'ForEach-Object { $_.Age * 2 + $_.Id % 7 }' }
        @{ Name = 'arith-long'; Family = 'Arithmetic'; Text = 'ForEach-Object { (($_.Age * 3 + $_.Id % 13) * 2 - $_.Rand) / 4 + $_.Score * 1.5 - ($_.Id - $_.Age) * 0.25 }' }

        @{ Name = 'string-like'; Family = 'String match'; Text = 'Where-Object { $_.Name -like "user1*" } | ForEach-Object { $_.Id }' }
        @{ Name = 'string-regex'; Family = 'String match'; Tiny = $true; Text = 'Where-Object { $_.Name -match "^user1[0-4]$" } | ForEach-Object { $_.Id }' }
        @{ Name = 'string-startswith'; Family = 'String match'; Text = 'Where-Object { $_.Name.StartsWith("user1") } | ForEach-Object { $_.Id }' }
        @{ Name = 'string-trim-upper'; Family = 'String build'; Text = 'ForEach-Object { $_.Note.Trim().ToUpper() }' }

        @{ Name = 'interp-short'; Family = 'String build'; Tiny = $true; Text = 'ForEach-Object { "id=$($_.Id)" }' }
        @{ Name = 'interp-line'; Family = 'String build'; Large = $true; OneShot = $true; Memory = $true; Text = 'Where-Object { $_.Age -gt 30 } | ForEach-Object { "$($_.Name);$($_.Dept);$($_.Site);age=$($_.Age);score=$($_.Score)" }' }

        @{ Name = 'first10'; OwnInput = $true; Family = 'Select -First/-Skip'; Tiny = $true; Large = $true; Text = 'Select-Object -First 10' }
        @{ Name = 'filter+first10'; OwnInput = $true; Family = 'Select -First/-Skip'; Tiny = $true; Large = $true; Text = 'Where-Object { $_.Age -gt 60 } | Select-Object -First 10' }
        @{ Name = 'rare-filter+first10'; OwnInput = $true; Family = 'Select -First/-Skip'; Text = 'Where-Object { $_.User -eq "u999" } | Select-Object -First 10' }
        @{ Name = 'skip100'; OwnInput = $true; Family = 'Select -First/-Skip'; Text = 'Select-Object -Skip 100 | ForEach-Object { $_.Id }' }

        @{ Name = 'sort-1key'; Family = 'Sort'; Tiny = $true; Large = $true; Memory = $true; Text = 'Sort-Object -Property Id -Descending' }
        @{ Name = 'sort-1key-ties'; Family = 'Sort'; Text = 'Sort-Object -Property Score' }
        @{ Name = 'sort-2keys'; Family = 'Sort'; Text = 'Sort-Object -Property Dept, Id' }
        @{ Name = 'sort-2keys-desc'; Family = 'Sort'; Text = 'Sort-Object -Property Dept, Id -Descending' }
        @{ Name = 'sort+top10'; Family = 'Sort'; Text = 'Sort-Object -Property Score -Descending | Select-Object -First 10 -Property Id, Score' }
        @{ Name = 'filter+sort+top10'; Family = 'Sort'; Text = 'Where-Object { $_.Age -gt 30 } | Sort-Object -Property Id -Descending | Select-Object -First 10 -Property Id, Score' }

        @{ Name = 'group-low'; Family = 'Group'; Tiny = $true; Large = $true; OneShot = $true; Memory = $true; Text = 'Group-Object -Property Dept' }
        @{ Name = 'group-low-noelement'; Family = 'Group'; Text = 'Group-Object -Property Dept -NoElement' }
        @{ Name = 'group-2keys'; Family = 'Group'; Text = 'Group-Object -Property Dept, Site -NoElement' }
        @{ Name = 'group-high'; Family = 'Group'; Memory = $true; Text = 'Group-Object -Property User' }
        @{ Name = 'group-high-noelement'; Family = 'Group'; Text = 'Group-Object -Property User -NoElement' }

        @{ Name = 'measure-count'; Family = 'Measure'; Text = 'Measure-Object' }
        @{ Name = 'measure-sum'; Family = 'Measure'; Text = 'Measure-Object -Property Score -Sum' }
        @{ Name = 'measure-4stats'; Family = 'Measure'; Tiny = $true; Large = $true; OneShot = $true; Text = 'Measure-Object -Property Score -Sum -Average -Maximum -Minimum' }

        @{ Name = 'report-group-sort-line'; Family = 'Report (3-5 stages)'; Tiny = $true; Large = $true; OneShot = $true; Memory = $true; Text = 'Where-Object { $_.Age -gt 25 } | Group-Object -Property Site | Sort-Object -Property Count -Descending | ForEach-Object { "$($_.Name): $($_.Count)" }' }
        @{ Name = 'report-top5'; Family = 'Report (3-5 stages)'; Text = 'Where-Object { $_.Score -gt 20 } | Group-Object -Property User -NoElement | Sort-Object -Property Count, Name -Descending | Select-Object -First 5 -Property Name, Count' }
        @{ Name = 'report-sort-lines'; OwnInput = $true; Family = 'Report (3-5 stages)'; Text = 'Where-Object { $_.Dept -eq "eng" } | Sort-Object -Property Id -Descending | Select-Object -First 100 | ForEach-Object { "$($_.Id) $($_.Name) $($_.Score)" }' }
        @{ Name = 'report-filter-measure'; Family = 'Report (3-5 stages)'; Text = 'Where-Object { $_.Age -gt 30 } | Where-Object { $_.Site -like "site0*" } | Measure-Object -Property Score -Sum -Average' }
        @{ Name = 'report-5stage'; Family = 'Report (3-5 stages)'; Text = 'Where-Object { $_.Age -gt 25 } | Group-Object -Property Site | Where-Object { $_.Count -gt 1 } | Sort-Object -Property Name | ForEach-Object { "$($_.Name.ToUpper())=$($_.Count)" }' }
    )

    # The property Rand holds 0..99 in equal shares, so "Rand -lt n" keeps n percent of the input exactly.
    Selectivity = @{
        Percent = @(1, 10, 25, 50, 90, 100)
        Pipelines = @(
            @{ Name = 'filter only'; Text = 'Where-Object { $_.Rand -lt {0} }' }
            @{ Name = 'filter + build a line'; Text = 'Where-Object { $_.Rand -lt {0} } | ForEach-Object { "$($_.Name):$($_.Id)" }' }
        )
    }

    Shapes = @(
        @{ Shape = 'pscustomobject, 9 properties'; Data = 'object'; Name = 'filter+project'; Text = 'Where-Object { $_.Age -gt 40 } | ForEach-Object { $_.Id }' }
        @{ Shape = 'pscustomobject, 9 properties'; Data = 'object'; Name = 'group'; Text = 'Group-Object -Property Dept -NoElement' }
        @{ Shape = 'pscustomobject, 40 properties'; Data = 'wide'; Name = 'filter+project'; Text = 'Where-Object { $_.P38 -gt 40 } | ForEach-Object { $_.P39 }' }
        @{ Shape = 'pscustomobject, 40 properties'; Data = 'wide'; Name = 'group'; Text = 'Group-Object -Property P37 -NoElement' }
        @{ Shape = 'hashtable'; Data = 'hashtable'; Name = 'filter+project'; Text = 'Where-Object { $_.Age -gt 40 } | ForEach-Object { $_.Id }' }
        @{ Shape = 'hashtable'; Data = 'hashtable'; Name = 'group'; Text = 'Group-Object -Property Dept -NoElement' }
        @{ Shape = 'int'; Data = 'int'; Name = 'filter+project'; Text = 'Where-Object { $_ % 3 -eq 0 } | ForEach-Object { $_ * 2 }' }
        @{ Shape = 'int'; Data = 'int'; Name = 'measure'; Text = 'Measure-Object -Sum -Average -Maximum -Minimum' }
        @{ Shape = 'double'; Data = 'double'; Name = 'filter+project'; Text = 'Where-Object { $_ -gt 50 } | ForEach-Object { $_ * 1.5 }' }
        @{ Shape = 'double'; Data = 'double'; Name = 'measure'; Text = 'Measure-Object -Sum -Average -Maximum -Minimum' }
        @{ Shape = 'string'; Data = 'string'; Name = 'filter+project'; Text = 'Where-Object { $_ -like "*ERROR*" } | ForEach-Object { $_.ToLower() }' }
        @{ Shape = 'string'; Data = 'string'; Name = 'regex filter'; Text = 'Where-Object { $_ -match "code=(4|5)\d\d" }' }
        @{ Shape = '.NET FileInfo'; Data = 'fileinfo'; Name = 'filter+project'; Text = 'Where-Object { $_.Length -gt 100000 } | ForEach-Object { $_.Name }' }
        @{ Shape = '.NET FileInfo'; Data = 'fileinfo'; Name = 'measure'; Text = 'Measure-Object -Property Length -Sum -Maximum' }
        @{ Shape = '.NET Process'; Data = 'process'; Name = 'filter+project'; Text = 'Where-Object { $_.Id -gt 5000 } | ForEach-Object { $_.ProcessName }' }
        @{ Shape = '.NET Process'; Data = 'process'; Name = 'group'; Text = 'Group-Object -Property ProcessName -NoElement' }
    )

    Fallback = @{
        # Rejected when the text is parsed: no compile, no fused run.
        Rejected = @(
            @{ Name = 'cast expression'; Text = 'ForEach-Object { [string]$_.Id }' }
            @{ Name = 'two statements'; Text = 'ForEach-Object { $x = $_.Id; $x * 2 }' }
            @{ Name = 'group by scriptblock'; Text = 'Group-Object -Property { $_.Age -gt 40 } -NoElement' }
            @{ Name = 'other command (Sort -Unique)'; Text = 'Sort-Object -Property Age -Unique' }
        )
        # Compiled, then an unsupported value at the first or the last object stops the fused run.
        Bail = @(
            @{ Name = 'bail at first object'; Text = 'ForEach-Object { $_.First * 2 }' }
            @{ Name = 'bail at last object'; Text = 'ForEach-Object { $_.Last * 2 }' }
            @{ Name = 'bail at last object (line build)'; Text = 'ForEach-Object { "$($_.Name);$($_.Dept);$($_.Last * 2)" }' }
        )
    }
}
