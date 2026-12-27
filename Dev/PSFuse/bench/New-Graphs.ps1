<#
.SYNOPSIS
    Draws the SVG graphs of the PSFuse experiment from the summary CSV files.

.DESCRIPTION
    Reads summary-*.csv and examples.csv in the result folder and writes one SVG file per graph. It has no
    dependencies and takes no measurement. A graph is skipped with a warning when its CSV file does not exist.

.PARAMETER ResultPath
    The folder with the summary CSV files. The default is the results folder of the experiment.

.PARAMETER GraphPath
    The folder for the SVG files. The default is the graphs folder of the experiment.

.EXAMPLE
    .\bench\New-Graphs.ps1

.NOTES
    Version: 1.0.20261226.0
#>
#Requires -Version 7.0
[CmdletBinding()]
[OutputType([void])]
param (
    [ValidateNotNullOrEmpty()]
    [string]$ResultPath = (Join-Path -Path $PSScriptRoot -ChildPath '../results'),

    [ValidateNotNullOrEmpty()]
    [string]$GraphPath = (Join-Path -Path $PSScriptRoot -ChildPath '../graphs')
)

$ErrorActionPreference = 'Stop'
$objCulture = [System.Globalization.CultureInfo]::InvariantCulture
$ResultPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($ResultPath)
$GraphPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($GraphPath)
[void][System.IO.Directory]::CreateDirectory($GraphPath)

# Blue is always the fused engine and orange is always the stock engine.
$strFusedColor = '#257de0'
$strStockColor = '#f47230'
$arrSeriesColors = @('#257de0', '#f47230', '#00b894', '#f2a600', '#ee7fac')
$strInk = '#191919'
$strMutedInk = '#595959'
$strGrid = '#e7e7e7'


function Format-Number {
    # .SYNOPSIS
    # Formats a number for a label.
    #
    # .DESCRIPTION
    # Uses three significant digits below 100 and thousands separators above, with the invariant culture.
    #
    # .PARAMETER Value
    # The number.
    #
    # .EXAMPLE
    # Format-Number -Value 1234.5
    #
    # # 1,235
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [string] The text.
    #
    # .NOTES
    # Private helper of this script. It is not a public API and can change without notice.
    #
    # Version: 1.0.20261226.0
    [CmdletBinding()]
    [OutputType([string])]
    param (
        [double]$Value
    )

    if ([Math]::Abs($Value) -ge 100) {
        return $Value.ToString('N0', $objCulture)
    }
    if ([Math]::Abs($Value) -ge 10) {
        return $Value.ToString('0.#', $objCulture)
    }
    return $Value.ToString('0.##', $objCulture)
}


function Get-SvgText {
    # .SYNOPSIS
    # Returns an SVG text element.
    #
    # .DESCRIPTION
    # Escapes the text and writes the coordinates with the invariant culture.
    #
    # .PARAMETER X
    # The horizontal position.
    #
    # .PARAMETER Y
    # The baseline.
    #
    # .PARAMETER Text
    # The text.
    #
    # .PARAMETER Anchor
    # The text anchor: start, middle or end.
    #
    # .PARAMETER Size
    # The font size in pixels.
    #
    # .PARAMETER Color
    # The text color.
    #
    # .PARAMETER Weight
    # The font weight.
    #
    # .EXAMPLE
    # Get-SvgText -X 10 -Y 20 -Text 'Title'
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [string] The element.
    #
    # .NOTES
    # Private helper of this script. It is not a public API and can change without notice.
    #
    # Version: 1.0.20261226.0
    [CmdletBinding()]
    [OutputType([string])]
    param (
        [double]$X,
        [double]$Y,
        [string]$Text,
        [string]$Anchor = 'start',
        [int]$Size = 12,
        [string]$Color = $strMutedInk,
        [string]$Weight = '400'
    )

    return [string]::Format($objCulture, '<text x="{0:0.#}" y="{1:0.#}" text-anchor="{2}" font-size="{3}" font-weight="{4}" fill="{5}">{6}</text>',
        $X, $Y, $Anchor, $Size, $Weight, $Color, [System.Security.SecurityElement]::Escape($Text))
}


function Get-SvgLine {
    # .SYNOPSIS
    # Returns an SVG line element.
    #
    # .DESCRIPTION
    # Writes the coordinates with the invariant culture.
    #
    # .PARAMETER X1
    # The start, horizontal.
    #
    # .PARAMETER Y1
    # The start, vertical.
    #
    # .PARAMETER X2
    # The end, horizontal.
    #
    # .PARAMETER Y2
    # The end, vertical.
    #
    # .PARAMETER Color
    # The line color.
    #
    # .PARAMETER Width
    # The line width in pixels.
    #
    # .PARAMETER Dash
    # The dash pattern. An empty string draws a solid line.
    #
    # .EXAMPLE
    # Get-SvgLine -X1 0 -Y1 0 -X2 10 -Y2 0
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [string] The element.
    #
    # .NOTES
    # Private helper of this script. It is not a public API and can change without notice.
    #
    # Version: 1.0.20261226.0
    [CmdletBinding()]
    [OutputType([string])]
    param (
        [double]$X1,
        [double]$Y1,
        [double]$X2,
        [double]$Y2,
        [string]$Color = $strGrid,
        [double]$Width = 1,
        [string]$Dash = ''
    )

    $strDash = if ($Dash) { " stroke-dasharray=""$Dash""" } else { '' }
    return [string]::Format($objCulture, '<line x1="{0:0.#}" y1="{1:0.#}" x2="{2:0.#}" y2="{3:0.#}" stroke="{4}" stroke-width="{5}"{6}/>',
        $X1, $Y1, $X2, $Y2, $Color, $Width, $strDash)
}


function Save-Svg {
    # .SYNOPSIS
    # Writes a graph with its title, subtitle and legend.
    #
    # .DESCRIPTION
    # Adds the white background and the accessible title and description, and saves the file as UTF-8 with LF line
    # endings.
    #
    # .PARAMETER Name
    # The file name.
    #
    # .PARAMETER Title
    # The title.
    #
    # .PARAMETER Subtitle
    # The line below the title: what the axis shows and which direction is better.
    #
    # .PARAMETER Width
    # The width in pixels.
    #
    # .PARAMETER Height
    # The height in pixels.
    #
    # .PARAMETER Body
    # The SVG elements of the plot.
    #
    # .PARAMETER Legend
    # Names and colors of the legend entries, in order.
    #
    # .EXAMPLE
    # Save-Svg -Name 'a.svg' -Title 'Title' -Subtitle 'Axis' -Width 800 -Height 400 -Body $arrElements
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # None.
    #
    # .NOTES
    # Private helper of this script. It is not a public API and can change without notice.
    #
    # Version: 1.0.20261226.0
    [CmdletBinding()]
    [OutputType([void])]
    param (
        [string]$Name,
        [string]$Title,
        [string]$Subtitle,
        [int]$Width,
        [int]$Height,
        [string[]]$Body,
        [System.Collections.IDictionary]$Legend = @{}
    )

    $listLines = [System.Collections.Generic.List[string]]::new()
    $listLines.Add("<svg xmlns=""http://www.w3.org/2000/svg"" viewBox=""0 0 $Width $Height"" width=""$Width"" height=""$Height"" role=""img"" aria-labelledby=""t d"" font-family=""system-ui, -apple-system, 'Segoe UI', sans-serif"">")
    $listLines.Add("<title id=""t"">$([System.Security.SecurityElement]::Escape($Title))</title>")
    $listLines.Add("<desc id=""d"">$([System.Security.SecurityElement]::Escape($Subtitle))</desc>")
    $listLines.Add("<rect width=""$Width"" height=""$Height"" fill=""#ffffff""/>")
    $listLines.Add((Get-SvgText -X 20 -Y 30 -Text $Title -Size 18 -Color $strInk -Weight '600'))
    $listLines.Add((Get-SvgText -X 20 -Y 50 -Text $Subtitle -Size 13))
    $dblX = 20
    foreach ($strKey in $Legend.Keys) {
        $listLines.Add([string]::Format($objCulture, '<rect x="{0:0.#}" y="62" width="12" height="12" rx="2" fill="{1}"/>', $dblX, $Legend[$strKey]))
        $listLines.Add((Get-SvgText -X ($dblX + 18) -Y 72 -Text $strKey -Size 12))
        $dblX += 18 + 6.8 * $strKey.Length + 22
    }
    $listLines.AddRange($Body)
    $listLines.Add('</svg>')
    $strPath = Join-Path -Path $GraphPath -ChildPath $Name
    [System.IO.File]::WriteAllText($strPath, ($listLines -join "`n") + "`n", [System.Text.UTF8Encoding]::new($false))
    Write-Host ("  {0}" -f $Name)
}


function Get-BarBody {
    # .SYNOPSIS
    # Draws horizontal bars.
    #
    # .DESCRIPTION
    # Draws one band per row and one bar per value in the row. On a logarithmic axis the bars start at 1, so a value
    # below 1 points to the left.
    #
    # .PARAMETER Row
    # Rows with the properties Label, Values, Colors and, optionally, Points.
    #
    # .PARAMETER Tick
    # The axis values. The first and the last value are the ends of the axis.
    #
    # .PARAMETER Log
    # Uses a logarithmic axis.
    #
    # .PARAMETER Reference
    # The value of a dashed reference line. Zero draws no line.
    #
    # .PARAMETER ReferenceText
    # The name of the reference line.
    #
    # .PARAMETER Suffix
    # The unit after each number.
    #
    # .PARAMETER Left
    # The left edge of the plot.
    #
    # .PARAMETER Right
    # The right edge of the plot.
    #
    # .PARAMETER Top
    # The top edge of the plot.
    #
    # .PARAMETER Band
    # The height of one row.
    #
    # .EXAMPLE
    # Get-BarBody -Row $arrRows -Tick 0, 50, 100
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [string] The SVG elements.
    #
    # .NOTES
    # Private helper of this script. It is not a public API and can change without notice.
    #
    # Version: 1.0.20261226.0
    [CmdletBinding()]
    [OutputType([string])]
    param (
        [object[]]$Row,
        [double[]]$Tick,
        [switch]$Log,
        [double]$Reference = 0,
        [string]$ReferenceText = '',
        [string]$Suffix = '',
        [double]$Left = 220,
        [double]$Right = 800,
        [double]$Top = 100,
        [double]$Band = 34
    )

    $dblMinimum = $Tick[0]
    $dblMaximum = $Tick[-1]
    $scriptblockScale = {
        param ([double]$Value)
        if ($Log) {
            return $Left + ($Right - $Left) * ([Math]::Log($Value) - [Math]::Log($dblMinimum)) / ([Math]::Log($dblMaximum) - [Math]::Log($dblMinimum))
        }
        return $Left + ($Right - $Left) * ($Value - $dblMinimum) / ($dblMaximum - $dblMinimum)
    }
    $dblBottom = $Top + $Band * $Row.Count
    foreach ($dblTick in $Tick) {
        $dblX = & $scriptblockScale $dblTick
        Get-SvgLine -X1 $dblX -Y1 $Top -X2 $dblX -Y2 $dblBottom
        Get-SvgText -X $dblX -Y ($dblBottom + 18) -Text ((Format-Number -Value $dblTick) + $Suffix) -Anchor 'middle'
    }
    $dblBase = & $scriptblockScale $(if ($Log) { 1 } else { $dblMinimum })
    for ($intRow = 0; $intRow -lt $Row.Count; $intRow++) {
        $objRow = $Row[$intRow]
        $dblBandTop = $Top + $Band * $intRow
        Get-SvgText -X ($Left - 10) -Y ($dblBandTop + $Band / 2 + 4) -Text $objRow.Label -Anchor 'end' -Color $strInk
        $intCount = $objRow.Values.Count
        $dblBar = [Math]::Min(18, ($Band - 8 - 2 * ($intCount - 1)) / $intCount)
        $dblY = $dblBandTop + ($Band - $dblBar * $intCount - 2 * ($intCount - 1)) / 2
        for ($intValue = 0; $intValue -lt $intCount; $intValue++) {
            $dblValue = [double]$objRow.Values[$intValue]
            $dblEnd = & $scriptblockScale ([Math]::Min($dblMaximum, [Math]::Max($dblMinimum, $dblValue)))
            $dblWidth = [Math]::Max(1, [Math]::Abs($dblEnd - $dblBase))
            [string]::Format($objCulture, '<rect x="{0:0.#}" y="{1:0.#}" width="{2:0.#}" height="{3:0.#}" rx="2" fill="{4}"/>',
                [Math]::Min($dblBase, $dblEnd), $dblY, $dblWidth, $dblBar, $objRow.Colors[$intValue])
            $dblLabelEdge = $dblEnd
            foreach ($dblPoint in @($objRow.Points)) {
                if ($null -eq $dblPoint) { continue }
                $dblPointX = & $scriptblockScale ([double]$dblPoint)
                [string]::Format($objCulture, '<circle cx="{0:0.#}" cy="{1:0.#}" r="4.5" fill="#0e3d7e" stroke="#ffffff" stroke-width="1.5"/>', $dblPointX, $dblY + $dblBar / 2)
                if ($dblEnd -ge $dblBase) { $dblLabelEdge = [Math]::Max($dblLabelEdge, $dblPointX + 4) }
            }
            $strLabel = (Format-Number -Value $dblValue) + $Suffix
            if ($dblEnd -ge $dblBase) {
                Get-SvgText -X ($dblLabelEdge + 7) -Y ($dblY + $dblBar / 2 + 4) -Text $strLabel -Color $strInk
            } else {
                Get-SvgText -X ($dblBase + 7) -Y ($dblY + $dblBar / 2 + 4) -Text $strLabel -Color $strInk
            }
            $dblY += $dblBar + 2
        }
    }
    if ($Reference -gt 0) {
        $dblX = & $scriptblockScale $Reference
        Get-SvgLine -X1 $dblX -Y1 ($Top - 4) -X2 $dblX -Y2 $dblBottom -Color $strMutedInk -Width 1.5 -Dash '6 4'
        Get-SvgText -X $dblX -Y ($Top - 8) -Text $ReferenceText -Anchor 'middle'
    }
}


function Get-LineBody {
    # .SYNOPSIS
    # Draws a line chart.
    #
    # .DESCRIPTION
    # Draws one line with markers per series. Both axes can be logarithmic.
    #
    # .PARAMETER Series
    # Series with the properties Color and Points. Each point has the properties X and Y.
    #
    # .PARAMETER TickX
    # The values of the horizontal axis. The first and the last value are the ends of the axis.
    #
    # .PARAMETER TickY
    # The values of the vertical axis. The first and the last value are the ends of the axis.
    #
    # .PARAMETER LogX
    # Uses a logarithmic horizontal axis.
    #
    # .PARAMETER LogY
    # Uses a logarithmic vertical axis.
    #
    # .PARAMETER Reference
    # The value of a dashed horizontal reference line. Zero draws no line.
    #
    # .PARAMETER ReferenceText
    # The name of the reference line.
    #
    # .PARAMETER SuffixX
    # The unit of the horizontal axis labels.
    #
    # .PARAMETER SuffixY
    # The unit of the vertical axis labels.
    #
    # .PARAMETER TitleX
    # The title of the horizontal axis.
    #
    # .PARAMETER Left
    # The left edge of the plot.
    #
    # .PARAMETER Right
    # The right edge of the plot.
    #
    # .PARAMETER Top
    # The top edge of the plot.
    #
    # .PARAMETER Bottom
    # The bottom edge of the plot.
    #
    # .EXAMPLE
    # Get-LineBody -Series $arrSeries -TickX 0, 50, 100 -TickY 0, 10
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [string] The SVG elements.
    #
    # .NOTES
    # Private helper of this script. It is not a public API and can change without notice.
    #
    # Version: 1.0.20261226.0
    [CmdletBinding()]
    [OutputType([string])]
    param (
        [object[]]$Series,
        [double[]]$TickX,
        [double[]]$TickY,
        [switch]$LogX,
        [switch]$LogY,
        [double]$Reference = 0,
        [string]$ReferenceText = '',
        [string]$SuffixX = '',
        [string]$SuffixY = '',
        [string]$TitleX = '',
        [double]$Left = 80,
        [double]$Right = 800,
        [double]$Top = 100,
        [double]$Bottom = 400
    )

    $scriptblockShare = {
        param ([double]$Value, [double]$Low, [double]$High, [bool]$IsLog)
        if ($IsLog) {
            return ([Math]::Log($Value) - [Math]::Log($Low)) / ([Math]::Log($High) - [Math]::Log($Low))
        }
        return ($Value - $Low) / ($High - $Low)
    }
    $scriptblockX = { param ([double]$Value) $Left + ($Right - $Left) * (& $scriptblockShare $Value $TickX[0] $TickX[-1] $LogX) }
    $scriptblockY = { param ([double]$Value) $Bottom - ($Bottom - $Top) * (& $scriptblockShare $Value $TickY[0] $TickY[-1] $LogY) }
    foreach ($dblTick in $TickY) {
        $dblY = & $scriptblockY $dblTick
        Get-SvgLine -X1 $Left -Y1 $dblY -X2 $Right -Y2 $dblY
        Get-SvgText -X ($Left - 8) -Y ($dblY + 4) -Text ((Format-Number -Value $dblTick) + $SuffixY) -Anchor 'end'
    }
    foreach ($dblTick in $TickX) {
        $strTick = if ($dblTick -ge 1000000) { "$($dblTick / 1000000)M" } elseif ($dblTick -ge 1000) { "$($dblTick / 1000)k" } else { [string]$dblTick }
        Get-SvgText -X (& $scriptblockX $dblTick) -Y ($Bottom + 18) -Text ($strTick + $SuffixX) -Anchor 'middle'
    }
    Get-SvgText -X (($Left + $Right) / 2) -Y ($Bottom + 38) -Text $TitleX -Anchor 'middle'
    if ($Reference -gt 0) {
        $dblY = & $scriptblockY $Reference
        Get-SvgLine -X1 $Left -Y1 $dblY -X2 $Right -Y2 $dblY -Color $strMutedInk -Width 1.5 -Dash '6 4'
        Get-SvgText -X ($Left + 4) -Y ($dblY - 6) -Text $ReferenceText
    }
    foreach ($objSeries in $Series) {
        $arrCoordinates = foreach ($objPoint in $objSeries.Points) {
            [string]::Format($objCulture, '{0:0.#},{1:0.#}', (& $scriptblockX $objPoint.X), (& $scriptblockY $objPoint.Y))
        }
        "<polyline points=""$($arrCoordinates -join ' ')"" fill=""none"" stroke=""$($objSeries.Color)"" stroke-width=""2"" stroke-linejoin=""round"" stroke-linecap=""round""/>"
        foreach ($strCoordinate in $arrCoordinates) {
            $arrPair = $strCoordinate.Split(',')
            "<circle cx=""$($arrPair[0])"" cy=""$($arrPair[1])"" r=""4.5"" fill=""$($objSeries.Color)"" stroke=""#ffffff"" stroke-width=""1.5""/>"
        }
    }
}


function Get-LogTick {
    # .SYNOPSIS
    # Returns axis values for a logarithmic axis.
    #
    # .DESCRIPTION
    # Returns the powers of ten that enclose the values. With the switch Fine, the list also has 3 times each power,
    # and the ends are the nearest list values.
    #
    # .PARAMETER Value
    # The values to show.
    #
    # .PARAMETER Fine
    # Adds the values 3, 30, 300 and so on.
    #
    # .EXAMPLE
    # Get-LogTick -Value 0.5, 40
    #
    # # 0.1, 1, 10, 100
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [double] The axis values.
    #
    # .NOTES
    # Private helper of this script. It is not a public API and can change without notice.
    #
    # Version: 1.0.20261226.0
    [CmdletBinding()]
    [OutputType([double])]
    param (
        [double[]]$Value,
        [switch]$Fine
    )

    $objRange = $Value | Measure-Object -Minimum -Maximum
    $arrAll = foreach ($intPower in -6..7) {
        [Math]::Pow(10, $intPower)
        if ($Fine) { 3 * [Math]::Pow(10, $intPower) }
    }
    $dblLow = @($arrAll | Where-Object -FilterScript { $_ -le $objRange.Minimum })[-1]
    $dblHigh = @($arrAll | Where-Object -FilterScript { $_ -ge $objRange.Maximum })[0]
    $arrAll | Where-Object -FilterScript { $_ -ge $dblLow -and $_ -le $dblHigh }
}

$scriptblockLoad = {
    param ([string]$Name)
    $strPath = Join-Path -Path $ResultPath -ChildPath $Name
    if (-not (Test-Path -LiteralPath $strPath)) {
        Write-Warning ("Skipped the graphs that need {0}" -f $Name)
        return
    }
    Import-Csv -LiteralPath $strPath
}
Write-Host ("Graphs in {0}" -f $GraphPath)
$arrFamilies = @(& $scriptblockLoad 'summary-families.csv')

#region Speedup by family
$arrAt100k = @($arrFamilies | Where-Object -Property Size -EQ -Value '100000')
if ($arrAt100k.Count -gt 0) {
    $arrRows = @($arrAt100k | Group-Object -Property Family | ForEach-Object -Process {
            $arrValues = [double[]]$_.Group.Speedup
            [Array]::Sort($arrValues)
            $intMiddle = [Math]::Floor(($arrValues.Length - 1) / 2)
            $dblMedian = ($arrValues[$intMiddle] + $arrValues[$arrValues.Length - 1 - $intMiddle]) / 2
            [pscustomobject]@{
                Label = "$($_.Name) ($($arrValues.Length))"
                Values = @($dblMedian)
                Colors = @($(if ($dblMedian -ge 1) { $strFusedColor } else { $strStockColor }))
                Points = $arrValues
            }
        } | Sort-Object -Property { $_.Values[0] } -Descending)
    $arrTicks = @(Get-LogTick -Value ($arrAt100k | ForEach-Object -Process { [double]$_.Speedup }) -Fine)
    $arrBody = Get-BarBody -Row $arrRows -Tick $arrTicks -Log -Reference 1 -ReferenceText '1x = same speed' -Suffix 'x' -Top 116 -Band 32
    Save-Svg -Name '01-speedup-by-family.svg' -Title 'Speedup by pipeline family, 100,000 objects' -Subtitle 'Stock time / fused time, warm, log scale. Higher is better for PSFuse. Compile time is not included.' -Width 900 -Height (116 + 32 * $arrRows.Count + 40) -Body $arrBody -Legend ([ordered]@{ 'Family median, fused is faster' = $strFusedColor; 'Family median, stock is faster' = $strStockColor; 'One pipeline' = '#0e3d7e' })
}
#endregion Speedup by family

#region Scaling
$arrPanels = @('filter+property', 'group-low', 'sort-1key', 'filter+first10')
if ($arrFamilies.Count -gt 0) {
    $arrPanelRows = @($arrFamilies | Where-Object -Property Case -In -Value $arrPanels)
    $arrTicksY = @(Get-LogTick -Value ($arrPanelRows | ForEach-Object -Process { [double]$_.StockMedianMs; [double]$_.FusedMedianMs }))
    $arrTicksX = @(1, 10, 100, 1000, 10000, 100000, 1000000)
    $arrBody = for ($intPanel = 0; $intPanel -lt $arrPanels.Count; $intPanel++) {
        $dblLeft = 80 + ($intPanel % 2) * 430
        $dblTop = 118 + [Math]::Floor($intPanel / 2) * 320
        $arrPoints = @($arrPanelRows | Where-Object -Property Case -EQ -Value $arrPanels[$intPanel] | Sort-Object -Property { [int]$_.Size })
        $arrSeries = @(
            [pscustomobject]@{ Color = $strStockColor; Points = @($arrPoints | ForEach-Object -Process { [pscustomobject]@{ X = [double]$_.Size; Y = [double]$_.StockMedianMs } }) }
            [pscustomobject]@{ Color = $strFusedColor; Points = @($arrPoints | ForEach-Object -Process { [pscustomobject]@{ X = [double]$_.Size; Y = [double]$_.FusedMedianMs } }) }
        )
        Get-SvgText -X $dblLeft -Y ($dblTop - 12) -Text $arrPanels[$intPanel] -Size 14 -Color $strInk -Weight '600'
        Get-LineBody -Series $arrSeries -TickX $arrTicksX -TickY $arrTicksY -LogX -LogY -SuffixY ' ms' -TitleX 'Input objects' -Left $dblLeft -Right ($dblLeft + 340) -Top $dblTop -Bottom ($dblTop + 230)
    }
    Save-Svg -Name '02-scaling.svg' -Title 'Time by input size' -Subtitle 'Median time per call, warm, log-log scale. Lower is better. Compile time is not included.' -Width 900 -Height 730 -Body $arrBody -Legend ([ordered]@{ 'Stock' = $strStockColor; 'PSFuse' = $strFusedColor })
}
#endregion Scaling

#region One-shot break-even
$arrOneShot = @(& $scriptblockLoad 'summary-oneshot.csv')
if ($arrOneShot.Count -gt 0) {
    $arrNames = @($arrOneShot | Group-Object -Property Case | ForEach-Object -Process { $_.Name })
    $hashtableLegend = [ordered]@{}
    $arrSeries = @(for ($intSeries = 0; $intSeries -lt $arrNames.Count; $intSeries++) {
            $hashtableLegend[$arrNames[$intSeries]] = $arrSeriesColors[$intSeries]
            [pscustomobject]@{
                Color = $arrSeriesColors[$intSeries]
                Points = @($arrOneShot | Where-Object -Property Case -EQ -Value $arrNames[$intSeries] | Sort-Object -Property { [int]$_.Size } |
                        ForEach-Object -Process { [pscustomobject]@{ X = [double]$_.Size; Y = [double]$_.Speedup } })
            }
        })
    $arrTicksY = @(Get-LogTick -Value ($arrOneShot | ForEach-Object -Process { [double]$_.Speedup; 1 }) -Fine)
    $arrBody = Get-LineBody -Series $arrSeries -TickX @(1000, 10000, 30000, 100000, 300000) -TickY $arrTicksY -LogX -LogY -SuffixY 'x' -TitleX 'Input objects' -Reference 1 -ReferenceText '1x = break-even'
    Save-Svg -Name '03-break-even-one-run.svg' -Title 'One cold run in a new process: where PSFuse breaks even' -Subtitle 'Stock time / fused time including script load and compile, log-log scale. Below 1x PSFuse loses.' -Width 860 -Height 460 -Body $arrBody -Legend $hashtableLegend
}
#endregion One-shot break-even

#region Compile cost
$arrCompile = @(& $scriptblockLoad 'summary-compile.csv' | Sort-Object -Property { [double]$_.LaterCompileMs } -Descending)
if ($arrCompile.Count -gt 0) {
    $dblMaximum = ($arrCompile | ForEach-Object -Process { [double]$_.FirstCompileMs } | Measure-Object -Maximum).Maximum
    $dblStep = if ($dblMaximum -gt 500) { 200 } else { 100 }
    $arrTicks = @(for ($dblTick = 0; $dblTick -lt $dblMaximum + $dblStep; $dblTick += $dblStep) { $dblTick })
    $dblBottom = 100 + 20 * $arrCompile.Count
    $scriptblockX = { param ([double]$Value) 210 + 620 * $Value / $arrTicks[-1] }
    $arrBody = @(
        foreach ($dblTick in $arrTicks) {
            Get-SvgLine -X1 (& $scriptblockX $dblTick) -Y1 100 -X2 (& $scriptblockX $dblTick) -Y2 $dblBottom
            Get-SvgText -X (& $scriptblockX $dblTick) -Y ($dblBottom + 18) -Text "$dblTick ms" -Anchor 'middle'
        }
        for ($intRow = 0; $intRow -lt $arrCompile.Count; $intRow++) {
            $dblY = 110 + 20 * $intRow
            $dblLater = & $scriptblockX $arrCompile[$intRow].LaterCompileMs
            $dblFirst = & $scriptblockX $arrCompile[$intRow].FirstCompileMs
            Get-SvgText -X 200 -Y ($dblY + 4) -Text $arrCompile[$intRow].Case -Anchor 'end' -Color $strInk
            Get-SvgLine -X1 $dblLater -Y1 $dblY -X2 $dblFirst -Y2 $dblY -Color '#c2c2c2' -Width 2
            [string]::Format($objCulture, '<circle cx="{0:0.#}" cy="{1:0.#}" r="5" fill="{2}"/>', $dblLater, $dblY, $strFusedColor)
            [string]::Format($objCulture, '<circle cx="{0:0.#}" cy="{1:0.#}" r="5" fill="{2}"/>', $dblFirst, $dblY, $strStockColor)
        }
    )
    Save-Svg -Name '04-compile-cost.svg' -Title 'Compile cost per pipeline' -Subtitle 'Time of Get-FusedPlan, median of new processes. Paid once per pipeline text and process. Lower is better.' -Width 880 -Height ($dblBottom + 36) -Body $arrBody -Legend ([ordered]@{ 'Later compile in the same process' = $strFusedColor; 'First compile in a new process' = $strStockColor })
}
#endregion Compile cost

#region Selectivity
$arrSelectivity = @(& $scriptblockLoad 'summary-selectivity.csv')
if ($arrSelectivity.Count -gt 0) {
    $hashtableLegend = [ordered]@{}
    $arrNames = @($arrSelectivity | Select-Object -ExpandProperty Case -Unique)
    $arrSeries = @(for ($intSeries = 0; $intSeries -lt $arrNames.Count; $intSeries++) {
            $hashtableLegend[$arrNames[$intSeries]] = $arrSeriesColors[$intSeries]
            [pscustomobject]@{
                Color = $arrSeriesColors[$intSeries]
                Points = @($arrSelectivity | Where-Object -Property Case -EQ -Value $arrNames[$intSeries] |
                        ForEach-Object -Process { [pscustomobject]@{ X = [double]$_.Percent; Y = [double]$_.Speedup } })
            }
        })
    $dblMaximum = ($arrSelectivity | ForEach-Object -Process { [double]$_.Speedup } | Measure-Object -Maximum).Maximum
    $dblStep = if ($dblMaximum -gt 25) { 10 } else { 5 }
    $arrTicksY = @(for ($dblTick = 0; $dblTick -lt $dblMaximum + $dblStep; $dblTick += $dblStep) { $dblTick })
    $arrBody = Get-LineBody -Series $arrSeries -TickX @(0, 25, 50, 75, 100) -TickY $arrTicksY -SuffixX '%' -SuffixY 'x' -TitleX 'Share of the input that passes the filter' -Reference 1 -ReferenceText '1x = same speed'
    Save-Svg -Name '05-selectivity.svg' -Title 'Speedup by filter selectivity, 100,000 objects' -Subtitle 'Stock time / fused time, warm. Higher is better for PSFuse.' -Width 860 -Height 460 -Body $arrBody -Legend $hashtableLegend
}
#endregion Selectivity

#region Fallback overhead
$arrFallback = @(& $scriptblockLoad 'summary-fallback.csv')
if ($arrFallback.Count -gt 0) {
    $arrRows = @($arrFallback | Group-Object -Property Case | ForEach-Object -Process {
            $arrValues = foreach ($intSize in 10000, 100000) {
                $objCell = $_.Group | Where-Object -Property Size -EQ -Value ([string]$intSize)
                [Math]::Round([double]$objCell.FusedMedianMs / [double]$objCell.StockMedianMs, 2)
            }
            [pscustomobject]@{ Label = $_.Name; Values = @($arrValues); Colors = @('#84b9f3', '#1757ac'); Points = $null }
        })
    $dblMaximum = ($arrRows | ForEach-Object -Process { $_.Values } | Measure-Object -Maximum).Maximum
    $arrTicks = @(for ($dblTick = 0; $dblTick -lt $dblMaximum + 0.5; $dblTick += 0.5) { $dblTick })
    $arrBody = Get-BarBody -Row $arrRows -Tick $arrTicks -Reference 1 -ReferenceText '1x = plain stock' -Suffix 'x' -Top 116 -Band 44
    Save-Svg -Name '06-fallback-overhead.svg' -Title 'Cost of a fallback' -Subtitle 'Invoke-Fused time / plain stock time for pipelines that end on the stock engine. Lower is better.' -Width 900 -Height (116 + 44 * $arrRows.Count + 40) -Body $arrBody -Legend ([ordered]@{ '10,000 objects' = '#84b9f3'; '100,000 objects' = '#1757ac' })
}
#endregion Fallback overhead

#region Memory
$arrMemory = @(& $scriptblockLoad 'summary-memory.csv')
if ($arrMemory.Count -gt 0) {
    $arrRows = @($arrMemory | Group-Object -Property Case | ForEach-Object -Process {
            $objStock = $_.Group | Where-Object -Property Engine -EQ -Value 'stock'
            $objFused = $_.Group | Where-Object -Property Engine -EQ -Value 'fused'
            [pscustomobject]@{ Label = $_.Name; Values = @([double]$objStock.AllocatedMB, [double]$objFused.AllocatedMB); Colors = @($strStockColor, $strFusedColor); Points = $null }
        })
    $dblMaximum = ($arrRows | ForEach-Object -Process { $_.Values } | Measure-Object -Maximum).Maximum
    $dblStep = foreach ($dblCandidate in 50, 100, 200, 500, 1000, 2000) { if ($dblMaximum / $dblCandidate -le 6) { $dblCandidate; break } }
    $arrTicks = @(for ($dblTick = 0; $dblTick -lt $dblMaximum + $dblStep; $dblTick += $dblStep) { $dblTick })
    $arrBody = Get-BarBody -Row $arrRows -Tick $arrTicks -Suffix ' MB' -Band 44
    Save-Svg -Name '07-memory.svg' -Title 'Managed memory allocated by one call, 500,000 objects' -Subtitle 'GC.GetTotalAllocatedBytes after minus before the call, warm. Lower is better.' -Width 900 -Height (100 + 44 * $arrRows.Count + 40) -Body $arrBody -Legend ([ordered]@{ 'Stock' = $strStockColor; 'PSFuse' = $strFusedColor })
}
#endregion Memory

#region Input shapes
$arrShapes = @(& $scriptblockLoad 'summary-shapes.csv')
if ($arrShapes.Count -gt 0) {
    $arrRows = @($arrShapes | ForEach-Object -Process {
            [pscustomobject]@{
                Label = "$($_.Shape): $($_.Case)"
                Values = @([double]$_.Speedup)
                Colors = @($(if ([double]$_.Speedup -ge 1) { $strFusedColor } else { $strStockColor }))
                Points = $null
            }
        })
    $arrTicks = @(Get-LogTick -Value ($arrShapes | ForEach-Object -Process { [double]$_.Speedup; 1 }) -Fine)
    $arrBody = Get-BarBody -Row $arrRows -Tick $arrTicks -Log -Reference 1 -ReferenceText '1x = same speed' -Suffix 'x' -Left 310 -Right 840 -Top 116 -Band 26
    Save-Svg -Name '08-input-shapes.svg' -Title 'Speedup by input shape, 100,000 objects' -Subtitle 'Stock time / fused time, warm, log scale. Higher is better for PSFuse.' -Width 920 -Height (116 + 26 * $arrRows.Count + 40) -Body $arrBody -Legend ([ordered]@{ 'Fused is faster' = $strFusedColor; 'Stock is faster' = $strStockColor })
}
#endregion Input shapes

#region Wins, ties and losses
if ($arrFamilies.Count -gt 0) {
    $arrSizes = @($arrFamilies | ForEach-Object -Process { [int]$_.Size } | Sort-Object -Unique)
    $arrCases = @($arrFamilies | Group-Object -Property Case | Sort-Object -Property { $_.Group[0].Family }, Name)
    $intLeft = 190
    $intCell = 78
    $arrBody = @(
        for ($intColumn = 0; $intColumn -lt $arrSizes.Count; $intColumn++) {
            Get-SvgText -X ($intLeft + $intCell * ($intColumn + 0.5)) -Y 104 -Text $arrSizes[$intColumn].ToString('N0', $objCulture) -Anchor 'middle' -Color $strInk -Weight '600'
        }
        for ($intRow = 0; $intRow -lt $arrCases.Count; $intRow++) {
            $dblY = 112 + 22 * $intRow
            Get-SvgText -X ($intLeft - 10) -Y ($dblY + 15) -Text $arrCases[$intRow].Name -Anchor 'end' -Color $strInk
            foreach ($objCell in $arrCases[$intRow].Group) {
                $dblSpeedup = [double]$objCell.Speedup
                $strFill = if ($dblSpeedup -ge 5) { '#84b9f3' } elseif ($dblSpeedup -gt 1.1) { '#cce3fd' } elseif ($dblSpeedup -ge 0.9) { '#efefef' } elseif ($dblSpeedup -gt 0.2) { '#fde0d0' } else { '#f9b48f' }
                $dblX = $intLeft + $intCell * [Array]::IndexOf($arrSizes, [int]$objCell.Size)
                [string]::Format($objCulture, '<rect x="{0}" y="{1}" width="{2}" height="20" fill="{3}"/>', $dblX + 1, $dblY, $intCell - 2, $strFill)
                Get-SvgText -X ($dblX + $intCell / 2) -Y ($dblY + 14) -Text ((Format-Number -Value $dblSpeedup) + 'x') -Anchor 'middle' -Color $strInk
            }
        }
    )
    Save-Svg -Name '09-wins-and-losses.svg' -Title 'Wins, ties and losses by pipeline and input size' -Subtitle 'Stock time / fused time, warm. Columns: input objects. Empty cell: not measured.' -Width ($intLeft + $intCell * $arrSizes.Count + 20) -Height (112 + 22 * $arrCases.Count + 16) -Body $arrBody -Legend ([ordered]@{ 'Win, 5x or more' = '#84b9f3'; 'Win' = '#cce3fd'; 'Tie, 0.9x to 1.1x' = '#efefef'; 'Loss' = '#fde0d0'; 'Loss, 0.2x or less' = '#f9b48f' })
}
#endregion Wins, ties and losses

#region Examples
$arrExamples = @(& $scriptblockLoad 'examples.csv')
if ($arrExamples.Count -gt 0) {
    $arrRows = @($arrExamples | ForEach-Object -Process {
            [pscustomobject]@{ Label = "$($_.Example): $($_.Step)"; Values = @([double]$_.StockMs, [double]$_.FusedMs); Colors = @($strStockColor, $strFusedColor); Points = $null }
        })
    $arrTicks = @(Get-LogTick -Value ($arrRows | ForEach-Object -Process { $_.Values; 1 }))
    $arrBody = Get-BarBody -Row $arrRows -Tick $arrTicks -Log -Suffix ' ms' -Left 330 -Right 820 -Band 40
    Save-Svg -Name '10-examples.svg' -Title 'Use-case examples: stock and PSFuse' -Subtitle 'Median time per call, log scale. Lower is better. Compile time is not included unless the name says so.' -Width 920 -Height (100 + 40 * $arrRows.Count + 40) -Body $arrBody -Legend ([ordered]@{ 'Stock' = $strStockColor; 'PSFuse' = $strFusedColor })
}
#endregion Examples
