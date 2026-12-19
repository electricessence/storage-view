#Requires -Version 7
# make-screenshot.ps1 -- Draw docs/images/screenshot.svg.
# Usage: pwsh docs/make-screenshot.ps1
# Output: the interactive view of a made-up drive, as the tool
#         itself draws it, turned into an SVG.
# Exit:   0 on success
#
# Nothing is read from disk: the tree below is invented, so the
# picture holds nobody's real folder names.

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repo = Split-Path -Parent $PSScriptRoot
. (Join-Path $repo 'storage-view-ui.ps1')
. (Join-Path $repo 'storage-view-scan.ps1')

$width = 100
$height = 28
$cw = 9
$ch = 19

# ---------------------------------------------------------------------------
# The made-up drive: folder name -> GB.
# ---------------------------------------------------------------------------
$folders = [ordered]@{
    'Games' = 212.4; 'Videos' = 148.9; 'Projects' = 96.3; 'VMs' = 74.0
    'Photos' = 58.7; 'Users' = 41.2; 'Windows' = 33.6; 'Program Files' = 27.9
    'Music' = 9.8; 'Temp' = 3.1; 'Tools' = 1.4
}
$nodes = [System.Collections.ArrayList]::new()
$top = [SvNode]::new()
$top.Name = 'D:\'
$top.Parent = -1
[void]$nodes.Add($top)
$kids = [System.Collections.ArrayList]::new()
foreach ($name in $folders.Keys) {
    $n = [SvNode]::new()
    $n.Name = $name
    $n.Depth = 1
    $n.Size = [long]($folders[$name] * 1GB)
    $n.OwnSize = $n.Size
    $n.Files = 1
    $n.OwnFiles = 1
    [void]$kids.Add($nodes.Count)
    [void]$nodes.Add($n)
    $top.Size += $n.Size
    $top.Files++
}
$tree = New-SvTree @{
    Root = 'D:\'; Nodes = $nodes; Children = @{ 0 = $kids }
    AllNode = @(); AllName = @(); AllSize = @()
}
$state = New-UiState
$frame = Get-Frame $tree $state $width $height

# ---------------------------------------------------------------------------
# Play the escape codes onto a grid of cells.
# ---------------------------------------------------------------------------
function Get-Colour([int]$i) {
    $basic = '#000000', '#800000', '#008000', '#808000', '#000080', '#800080', '#008080', '#c0c0c0',
    '#808080', '#ff0000', '#00ff00', '#ffff00', '#0000ff', '#ff00ff', '#00ffff', '#ffffff'
    if ($i -lt 16) { return $basic[$i] }
    if ($i -ge 232) { $v = 8 + 10 * ($i - 232); return '#{0:x2}{0:x2}{0:x2}' -f $v }
    $steps = 0, 95, 135, 175, 215, 255
    $c = $i - 16
    return '#{0:x2}{1:x2}{2:x2}' -f $steps[[math]::Floor($c / 36)], $steps[[math]::Floor($c / 6) % 6], $steps[$c % 6]
}

$ink = '#d6dee9'
$paper = '#151b26'
$grid = [object[, ]]::new($height, $width)
$row = 0; $col = 0; $fg = ''; $bg = ''; $bold = $false
$esc = [char]27
foreach ($m in [regex]::Matches($frame, "$esc\[([0-9;?]*)([A-Za-z])|([^$esc])")) {
    if ($m.Groups[3].Success) {
        if ($row -lt $height -and $col -lt $width) { $grid[$row, $col] = @($m.Groups[3].Value, $fg, $bg, $bold) }
        $col++
        continue
    }
    $codes = @($m.Groups[1].Value.TrimStart('?') -split ';' | ForEach-Object { [int]('0' + $_) })
    switch -CaseSensitive ($m.Groups[2].Value) {
        'H' { $row = $codes[0] - 1; $col = $codes[1] - 1 }
        'm' {
            for ($k = 0; $k -lt $codes.Count; $k++) {
                if ($codes[$k] -eq 0) { $fg = ''; $bg = ''; $bold = $false }
                elseif ($codes[$k] -eq 1) { $bold = $true }
                elseif ($codes[$k] -eq 38) { $fg = Get-Colour $codes[$k + 2]; $k += 2 }
                elseif ($codes[$k] -eq 48) { $bg = Get-Colour $codes[$k + 2]; $k += 2 }
            }
        }
    }
}

# ---------------------------------------------------------------------------
# Cells to SVG: one rect per run of background, one text per run
# of the same style, stretched to the cells it covers.
# ---------------------------------------------------------------------------
$pad = 16
$bar = 30
$w = $width * $cw + 2 * $pad
$h = $height * $ch + 2 * $pad + $bar
$rects = [System.Text.StringBuilder]::new()
$texts = [System.Text.StringBuilder]::new()
for ($r = 0; $r -lt $height; $r++) {
    $y = $pad + $bar + $r * $ch
    foreach ($pass in 'bg', 'text') {
        $c = 0
        while ($c -lt $width) {
            $cell = $grid[$r, $c]
            if ($null -eq $cell) { $c++; continue }
            $start = $c
            $run = ''
            while ($c -lt $width -and $null -ne $grid[$r, $c] -and $(
                    if ($pass -eq 'bg') { $grid[$r, $c][2] -eq $cell[2] }
                    else { $grid[$r, $c][1] -eq $cell[1] -and $grid[$r, $c][3] -eq $cell[3] })) {
                $run += $grid[$r, $c][0]
                $c++
            }
            $x = $pad + $start * $cw
            if ($pass -eq 'bg') {
                if ($cell[2]) { [void]$rects.AppendLine("  <rect x=`"$x`" y=`"$y`" width=`"$(($c - $start) * $cw)`" height=`"$ch`" fill=`"$($cell[2])`" shape-rendering=`"crispEdges`"/>") }
                continue
            }
            $lead = $run.Length - $run.TrimStart().Length
            $said = $run.Trim()
            if (-not $said) { continue }
            $fill = if ($cell[1]) { $cell[1] } else { $ink }
            $weight = if ($cell[3]) { ' font-weight="700"' } else { '' }
            $escaped = [System.Security.SecurityElement]::Escape($said)
            [void]$texts.AppendLine("  <text x=`"$($x + $lead * $cw)`" y=`"$($y + 14)`" textLength=`"$($said.Length * $cw)`" lengthAdjust=`"spacingAndGlyphs`" xml:space=`"preserve`" fill=`"$fill`"$weight>$escaped</text>")
        }
    }
}

$svg = @"
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 $w $h" role="img" aria-labelledby="t d">
  <title id="t">storage-view, interactive view</title>
  <desc id="d">A terminal showing a drive as coloured blocks sized by the space each folder takes, beside a list of the same folders ranked largest first. Games is the largest, then Videos, Projects and VMs.</desc>
  <rect x="1" y="1" width="$($w - 2)" height="$($h - 2)" rx="12" fill="$paper" stroke="#3a4760" stroke-width="2"/>
  <circle cx="22" cy="20" r="6" fill="#d75f5f"/><circle cx="42" cy="20" r="6" fill="#d7af5f"/><circle cx="62" cy="20" r="6" fill="#87af5f"/>
  <g font-family="ui-monospace, 'Cascadia Mono', Consolas, 'SF Mono', Menlo, 'DejaVu Sans Mono', monospace" font-size="15">
$($rects.ToString().TrimEnd())
$($texts.ToString().TrimEnd())
  </g>
</svg>
"@
$out = Join-Path $PSScriptRoot 'images/screenshot.svg'
[System.IO.File]::WriteAllText($out, ($svg -replace "`r`n", "`n") + "`n")
Write-Output "wrote $out"
