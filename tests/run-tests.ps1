#Requires -Version 7
# run-tests.ps1 -- Tests for storage-view.
# Usage: pwsh tests/run-tests.ps1 [-ShowScreen]
# Output: one line per check, then a summary
# Exit:   0 when every check passes; 1 otherwise
#
# Covers the pure helpers in storage-view-ui.ps1, the scan in
# storage-view-scan.ps1 (one thread against several, reuse of an
# earlier scan, cancelling) and the report mode of both
# scripts. The live key loop is not covered: it needs a real
# terminal.

param(
    # Also print one drawn screen as plain text.
    [switch]$ShowScreen
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$toolDir = Split-Path -Parent $PSScriptRoot
. (Join-Path $toolDir 'storage-view-ui.ps1')
. (Join-Path $toolDir 'storage-view-scan.ps1')

$script:passed = 0
$script:failed = 0
function Check([string]$Name, [bool]$Ok, [string]$Detail = '') {
    # Write-Host, so a check inside a function does not end up
    # in that function's return value.
    if ($Ok) { $script:passed++; Write-Host "ok    $Name" }
    else { $script:failed++; Write-Host "FAIL  $Name  $Detail" }
}

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

# Build a tree from nested hashtables: @{ Name; Own (bytes of
# files directly inside); Kids; Big (name -> bytes, files of
# 1 MB or more, counted inside Own) }.
function New-TestTree($Spec) {
    $nodes = [System.Collections.Generic.List[object]]::new()
    $bigs = [System.Collections.Generic.List[object]]::new()
    $queue = [System.Collections.Generic.Queue[object]]::new()
    $queue.Enqueue(@($Spec, -1))
    while ($queue.Count -gt 0) {
        $spec, $parent = $queue.Dequeue()
        $own = if ($spec.ContainsKey('Own')) { [long]$spec.Own } else { [long]0 }
        $flags = if ($spec.ContainsKey('Flags')) { [int]$spec.Flags } else { 0 }
        $link = if ($spec.ContainsKey('Link')) { [string]$spec.Link } else { '' }
        $node = [pscustomobject]@{
            Name = $spec.Name; Parent = $parent; Size = $own; Files = [long]($own -gt 0)
            OwnSize = $own; OwnFiles = [long]($own -gt 0); Flags = $flags; Link = $link
        }
        $nodes.Add($node)
        $at = $nodes.Count - 1
        if ($spec.ContainsKey('Big')) {
            foreach ($name in $spec.Big.Keys) { $bigs.Add(@($at, $name, [long]$spec.Big[$name])) }
        }
        if ($spec.ContainsKey('Kids')) { foreach ($kid in $spec.Kids) { $queue.Enqueue(@($kid, $at)) } }
    }
    $children = @{}
    for ($i = $nodes.Count - 1; $i -ge 1; $i--) {
        $p = $nodes[$i].Parent
        $nodes[$p].Size += $nodes[$i].Size
        $nodes[$p].Files += $nodes[$i].Files
        if (-not $children.ContainsKey($p)) { $children[$p] = [System.Collections.Generic.List[int]]::new() }
        $children[$p].Add($i)
    }
    $sorted = @($bigs | Sort-Object { - $_[2] })
    $tree = @{
        Nodes = $nodes; Children = $children; Sep = '\'; ItemCache = @{}
        Mode = 'folders'; Up = $null; Notes = @{}
        BigNode = [int[]]@($sorted | ForEach-Object { $_[0] })
        BigName = [string[]]@($sorted | ForEach-Object { $_[1] })
        BigSize = [long[]]@($sorted | ForEach-Object { $_[2] })
    }
    Set-UiTreeOrder $tree
    return $tree
}

# Play a frame's escape codes onto a grid of characters, the
# way a terminal would. Returns the lines, whether any
# character landed outside the window, and how many cells were
# written more than once.
function ConvertTo-TestScreen([string]$Frame, [int]$Width, [int]$Height) {
    $grid = [char[][]]::new($Height)
    for ($r = 0; $r -lt $Height; $r++) { $grid[$r] = [char[]](' ' * $Width) }
    $row = 0; $col = 0; $outside = $false
    $seen = [bool[, ]]::new($Height, $Width)
    $twice = 0
    $i = 0
    while ($i -lt $Frame.Length) {
        if ($Frame[$i] -eq [char]27 -and $Frame[$i + 1] -eq '[') {
            $end = $i + 2
            while ($Frame[$end] -notmatch '[A-Za-z]') { $end++ }
            $body = $Frame.Substring($i + 2, $end - $i - 2)
            if ($Frame[$end] -ceq 'H') {
                $parts = $body.Split(';')
                $row = [int]$parts[0] - 1; $col = [int]$parts[1] - 1
            }
            $i = $end + 1
            continue
        }
        if ($row -ge $Height -or $col -ge $Width -or $row -lt 0 -or $col -lt 0) { $outside = $true }
        else {
            if ($seen[$row, $col]) { $twice++ }
            $seen[$row, $col] = $true
            $grid[$row][$col] = $Frame[$i]
        }
        $col++
        $i++
    }
    return @{ Lines = @($grid | ForEach-Object { -join $_ }); Outside = $outside; Twice = $twice }
}

$GB = 1GB
$sample = @{ Name = 'C:\'; Own = 22 * $GB; Big = @{ 'pagefile.sys' = 16 * $GB }; Kids = @(
        @{ Name = 'Home'; Kids = @(
                @{ Name = 'me'; Own = 3 * $GB; Kids = @(
                        @{ Name = 'Downloads'; Own = 44 * $GB; Big = @{ 'image.iso' = 6 * $GB; 'data.zip' = 3 * $GB } },
                        @{ Name = 'Videos'; Own = 11 * $GB; Big = @{ 'clip.mp4' = 4 * $GB } }
                    )
                },
                @{ Name = 'Public'; Own = 1 * $GB }
            )
        },
        @{ Name = 'Windows'; Own = 32 * $GB },
        @{ Name = 'Program Files'; Own = 24 * $GB },
        @{ Name = 'ProgramData'; Own = 9 * $GB },
        @{ Name = 'Tiny1'; Own = 1 * $GB },
        @{ Name = 'Tiny2'; Own = 1 * $GB },
        @{ Name = 'Empty' }
    )
}
$W = 100; $H = 24

# ---------------------------------------------------------------------------
# Formatting
# ---------------------------------------------------------------------------
Check 'size: bytes' ((Format-Size 10) -eq '10 B')
Check 'size: 1280 bytes is 1.3 KB' ((Format-Size 1280) -eq '1.3 KB')
Check 'size: 3 GB' ((Format-Size (3 * $GB)) -eq '3.0 GB')
Check 'text: cut at start' ((Limit-UiText 'abcdefghij' 6) -eq 'abcd..')
Check 'text: cut keeps end' ((Limit-UiText 'abcdefghij' 6 -KeepEnd) -eq '..ghij')
Check 'text: control characters are replaced' ((Limit-UiText "a$([char]27)[2Jb$([char]10)c" 20) -eq 'a?[2Jb?c')

# ---------------------------------------------------------------------------
# Layout
# ---------------------------------------------------------------------------
function Test-Layout([string]$Name, [double[]]$Values, [int]$Width, [int]$Height) {
    $rects = Get-TreemapLayout $Values $Width $Height
    $used = [bool[, ]]::new($Width, $Height)
    $inside = $true; $overlap = $false; $area = 0
    foreach ($r in $rects) {
        if ($null -eq $r) { continue }
        if ($r.X -lt 0 -or $r.Y -lt 0 -or $r.X + $r.W -gt $Width -or $r.Y + $r.H -gt $Height) { $inside = $false; continue }
        for ($x = $r.X; $x -lt $r.X + $r.W; $x++) {
            for ($y = $r.Y; $y -lt $r.Y + $r.H; $y++) {
                if ($used[$x, $y]) { $overlap = $true }
                $used[$x, $y] = $true
                $area++
            }
        }
    }
    Check "layout ${Name}: inside the area" $inside
    Check "layout ${Name}: no overlaps" (-not $overlap)
    Check "layout ${Name}: fills every cell" ($area -eq $Width * $Height) "covered $area of $($Width * $Height)"
    return , $rects
}
$typical = Test-Layout 'typical' ([double[]](131, 32, 24, 22, 9, 6, 3)) 56 19
[void](Test-Layout 'equal' ([double[]](1, 1, 1, 1, 1, 1)) 40 12)
[void](Test-Layout 'one huge' ([double[]](1000, 1, 1)) 30 10)
[void](Test-Layout 'many' ([double[]](1..40)) 80 30)
$one = Get-TreemapLayout ([double[]]@(5)) 20 6
Check 'layout: single value fills all' ($one[0].X -eq 0 -and $one[0].Y -eq 0 -and $one[0].W -eq 20 -and $one[0].H -eq 6)
$none = Get-TreemapLayout ([double[]](0, 0)) 20 6
Check 'layout: zero total gives no rects' ($null -eq $none[0] -and $null -eq $none[1])
$mixed = Get-TreemapLayout ([double[]](4, 0, 4)) 20 6
Check 'layout: a zero value gets no rect' ($null -eq $mixed[1] -and $null -ne $mixed[0] -and $null -ne $mixed[2])
Check 'layout: biggest value gets the biggest rect' (
    ($typical | Where-Object { $_ } | Sort-Object { $_.W * $_.H } -Descending)[0] -eq $typical[0])
$wide = @($typical | Where-Object { $_ -and $_.W -ge 2 * $_.H }).Count
Check 'layout: most blocks are wider than tall' ($wide -ge 5) "$wide of 7"

# ---------------------------------------------------------------------------
# Rows and the fold
# ---------------------------------------------------------------------------
$tree = New-TestTree $sample
$items = Get-ViewItems $tree 0
Check 'rows: largest first' (($items | ForEach-Object Label) -join ',' -eq
    'Home,Windows,Program Files,(files here),ProgramData,Tiny1,Tiny2')
Check 'rows: empty folder left out' (-not ($items | Where-Object Label -eq 'Empty'))
Check 'rows: ties sorted by name' ($items[5].Label -eq 'Tiny1' -and $items[6].Label -eq 'Tiny2')
$fold = Get-FoldStart $items $tree.Nodes[0].Size
Check 'fold: two rows under 2% are folded' ($fold -eq 5)
$blocks = Get-BlockItems $items $fold
Check 'fold: one grey block for them' ($blocks.Count -eq 6 -and $blocks[5].Kind -eq 'fold' -and $blocks[5].Label -eq '(2 smaller)')
$single = New-TestTree @{ Name = 'R'; Kids = @(@{ Name = 'Big'; Own = 99 * $GB }, @{ Name = 'Small'; Own = 1 * $GB }) }
$singleItems = Get-ViewItems $single 0
Check 'fold: a single small row is not folded' ((Get-FoldStart $singleItems $single.Nodes[0].Size) -eq 2)

# ---------------------------------------------------------------------------
# State
# ---------------------------------------------------------------------------
function Find-Node($Tree, [string]$Name) {
    for ($i = 0; $i -lt $Tree.Nodes.Count; $i++) { if ($Tree.Nodes[$i].Name -eq $Name) { return $i } }
    return -1
}
$homeDir = Find-Node $tree 'Home'
$me = Find-Node $tree 'me'
Check 'path: full path of a nested folder' ((Get-UiFullPath $tree $me) -eq 'C:\Home\me')

$s = New-UiState
Check 'state: no highlight at start' (-not $s.Lit)
Step-State $tree $s 'Enter' $W $H
Check 'state: Enter without a highlight does not move' ($s.Node -eq 0 -and $s.Message -ne '')
Step-State $tree $s 'Down' $W $H
Check 'state: first Down only turns the highlight on' ($s.Lit -and $s.Sel -eq 0)
Step-State $tree $s 'Up' $W $H
Check 'state: Up at the top row stays' ($s.Sel -eq 0)
Step-State $tree $s 'Down' $W $H
Check 'state: Down moves one row' ($s.Sel -eq 1)
Step-State $tree $s 'Enter' $W $H
Check 'state: Enter on a folder with no sub-folders stays' ($s.Node -eq 0 -and $s.Message -like 'No folders inside Windows*')
Step-State $tree $s 'Up' $W $H
Step-State $tree $s 'Enter' $W $H
Check 'state: Enter opens the highlighted folder' ($s.Node -eq $homeDir -and $s.Sel -eq 0)
Step-State $tree $s 'Up' $W $H
Check 'state: inside a folder, Up reaches the up row' ($s.Sel -eq -1)
Step-State $tree $s 'Enter' $W $H
Check 'state: Enter on the up row goes up, same folder selected' ($s.Node -eq 0 -and $s.Sel -eq 0)
Step-State $tree $s 'Enter' $W $H
Step-State $tree $s 'Enter' $W $H
Check 'state: two levels down' ($s.Node -eq $me)
Step-State $tree $s 'Back' $W $H
Check 'state: Backspace goes up one level' ($s.Node -eq $homeDir -and (Get-ViewItems $tree $homeDir)[$s.Sel].Label -eq 'me')
Step-State $tree $s 'Back' $W $H
Step-State $tree $s 'Back' $W $H
Check 'state: top folder cannot go up when nothing is above' ($s.Node -eq 0 -and $s.Message -eq 'Already at the top.' -and $null -eq $s.Request)
for ($n = 0; $n -lt 20; $n++) { Step-State $tree $s 'Down' $W $H }
Check 'state: Down stops at the last row' ($s.Sel -eq $items.Count - 1)
Step-State $tree $s 'Files' $W $H
Check 'state: F opens the files panel' ($s.Files)
Step-State $tree $s 'Files' $W $H
Check 'state: F closes it again' (-not $s.Files)
Step-State $tree $s 'Quit' $W $H
Check 'state: Q quits' ($s.Quit)

# Going above the scanned folder, and the drive list.
$above = New-TestTree $sample
$above.Up = @{ Kind = 'scan'; Path = 'X:\parent'; Label = 'X:\parent (new scan)' }
$s = New-UiState
Check 'up: the top folder has an up row when something is above' ((Get-UiUpRows $above $s) -eq 1 -and (Get-UiUpRows $tree $s) -eq 0)
Step-State $above $s 'Back' $W $H
Check 'up: Backspace at the top asks for a scan of the parent' ($s.Request.Kind -eq 'scan' -and $s.Request.Path -eq 'X:\parent' -and $s.Node -eq 0)
$s = New-UiState
Step-State $above $s 'Down' $W $H
Step-State $above $s 'Up' $W $H
Check 'up: the up row can be highlighted at the top' ($s.Sel -eq -1)
Step-State $above $s 'Enter' $W $H
$screen = ConvertTo-TestScreen (Get-Frame $above $s $W $H) $W $H
Check 'up: detail line gives the full path' ($screen.Lines[$H - 2] -like 'Up to X:\parent   Enter scans it*')
Check 'up: Enter on it asks for the scan' ($s.Request.Kind -eq 'scan')
$s = New-UiState
$upHit = Get-UiHit $above $s $W $H ((Get-UiGeometry $W $H).PanelX + 5) 3
Check 'up: a click on the up row is found' ($upHit -eq -3)
Step-State $above $s 'Click' $W $H $upHit
Check 'up: and asks for the scan' ($s.Request.Kind -eq 'scan' -and -not $s.Lit)
$screen = ConvertTo-TestScreen (Get-Frame $above (New-UiState) $W $H) $W $H
Check 'up: the row names where it leads' ($screen.Lines[3] -like '*.. up to X:\parent (new scan)*' -and -not $screen.Outside)
$above.Up = @{ Kind = 'drives'; Path = ''; Label = 'the list of drives' }
$s = New-UiState
Step-State $above $s 'Back' $W $H
Check 'up: at a drive root it asks for the drive list' ($s.Request.Kind -eq 'drives')

$drives = New-TestTree @{ Name = 'Drives'; Kids = @(@{ Name = 'X:\'; Own = 200 * $GB }, @{ Name = 'Y:\'; Own = 50 * $GB }) }
$drives.Mode = 'drives'
$drives.Notes = @{ 1 = '10.0 GB free of 210.0 GB'; 2 = '5.0 GB free of 55.0 GB' }
$s = New-UiState
Step-State $drives $s 'Click' $W $H 1
Check 'drives: opening a drive asks for a scan of it' ($s.Request.Kind -eq 'scan' -and $s.Request.Path -eq 'Y:\' -and $s.Node -eq 0)
$s = New-UiState
Step-State $drives $s 'Down' $W $H
$screen = ConvertTo-TestScreen (Get-Frame $drives $s $W $H) $W $H
Check 'drives: detail line shows used and free space' ($screen.Lines[$H - 2] -like 'X:\   200.0 GB used   10.0 GB free of 210.0 GB   Enter scans it*' -and -not $screen.Outside) $screen.Lines[$H - 2]
Check 'drives: no up row above the drive list' ((Get-UiUpRows $drives $s) -eq 0)

# Scrolling, in a window with few list rows.
$long = New-TestTree @{ Name = 'R'; Kids = @(1..30 | ForEach-Object { @{ Name = "d$_"; Own = $_ * $GB } }) }
$s = New-UiState
for ($n = 0; $n -lt 15; $n++) { Step-State $long $s 'Down' 80 15 }
$rows = (Get-UiGeometry 80 15).Rows
Check 'scroll: the highlighted row stays visible' ($s.Sel -ge $s.Scroll -and $s.Sel -lt $s.Scroll + $rows) "sel $($s.Sel) scroll $($s.Scroll) rows $rows"
Check 'scroll: it did scroll' ($s.Scroll -gt 0)
for ($n = 0; $n -lt 15; $n++) { Step-State $long $s 'Up' 80 15 }
Check 'scroll: back up returns to the top' ($s.Sel -eq 0 -and $s.Scroll -eq 0)
# 30 folders of 1..30 GB: the 9 smallest are under 2%, so
# the fold starts at row 21.
$s = New-UiState
$longGeo = Get-UiGeometry 80 15
$longMap = Get-UiBlockRects $long $s $longGeo
$grey = $longMap.Rects[$longMap.Blocks.Count - 1]
$hit = Get-UiHit $long $s 80 15 $grey.X ($longGeo.MapTop + $grey.Y)
Check 'hit: the grey block is found on screen' ($hit -eq -2)
Step-State $long $s 'Click' 80 15 $hit
Check 'click: grey block scrolls the list to the small rows' ($s.Scroll -eq 21 -and -not $s.Lit) "scroll $($s.Scroll)"

# ---------------------------------------------------------------------------
# Mouse: hit test and clicks
# ---------------------------------------------------------------------------
$s = New-UiState
$geo = Get-UiGeometry $W $H
$map = Get-UiBlockRects $tree $s $geo
$agree = $true
for ($b = 0; $b -lt $map.Rects.Count; $b++) {
    $r = $map.Rects[$b]
    if ($null -eq $r) { continue }
    $hit = Get-UiHit $tree $s $W $H ($r.X + [int]($r.W / 2)) ($geo.MapTop + $r.Y + [int]($r.H / 2))
    $want = if ($map.Blocks[$b].Kind -eq 'fold') { -2 } else { $b }
    if ($hit -ne $want) { $agree = $false }
}
Check 'hit: centre of every block finds that block' $agree
Check 'hit: a list row finds its row' ((Get-UiHit $tree $s $W $H ($geo.PanelX + 5) ($geo.MapTop + 2)) -eq 1)
Check 'hit: the rule line finds nothing' ((Get-UiHit $tree $s $W $H 5 1) -eq -1)
$hints = Get-UiHints $s $W
$back = $hints | Where-Object Key -eq 'Backspace'
Check 'hit: the Backspace hint means go up' ((Get-UiHit $tree $s $W $H ($back.X + 1) ($H - 1)) -eq -3)
Step-State $tree $s 'Click' $W $H 0
Check 'click: opens at once, no highlight' ($s.Node -eq $homeDir -and -not $s.Lit)
Check 'hit: inside a folder the first list row is the up row' ((Get-UiHit $tree $s $W $H ($geo.PanelX + 5) ($geo.MapTop + 1)) -eq -3)
Step-State $tree $s 'Click' $W $H -3
Check 'click: the up row goes up' ($s.Node -eq 0)
Step-State $tree $s 'Click' $W $H -2
Check 'click: grey block points at the list' ($s.Node -eq 0 -and $s.Message -like 'The smaller ones*')
Step-State $tree $s 'Click' $W $H -1
Check 'click: empty space does nothing' ($s.Node -eq 0)
Step-State $tree $s 'Click' $W $H -4
Check 'click: the F hint opens the files panel' ($s.Files)

# ---------------------------------------------------------------------------
# Input parsing
# ---------------------------------------------------------------------------
Check 'input: arrow up' ((ConvertFrom-UiInput '[A').Key -eq 'Up')
Check 'input: arrow down, application form' ((ConvertFrom-UiInput 'OB').Key -eq 'Down')
$click = ConvertFrom-UiInput '[<0;12;5M'
Check 'input: left press gives a click at 0-based cell' ($click.Key -eq 'Click' -and $click.Col -eq 11 -and $click.Row -eq 4)
Check 'input: button release is ignored' ((ConvertFrom-UiInput '[<0;12;5m').Key -eq '')
Check 'input: wheel is ignored' ((ConvertFrom-UiInput '[<64;12;5M').Key -eq '')
Check 'input: the back button goes up' ((ConvertFrom-UiInput '[<128;12;5M').Key -eq 'Back')
Check 'input: focus gained and lost' ((ConvertFrom-UiInput '[I').Key -eq 'FocusIn' -and (ConvertFrom-UiInput '[O').Key -eq 'FocusOut')
Check 'input: left and right arrows do nothing' ((ConvertFrom-UiInput '[C').Key -eq '' -and (ConvertFrom-UiInput '[D').Key -eq '')
Check 'keys: Backspace and Escape go up' ((ConvertTo-UiKey 'Backspace' $false) -eq 'Back' -and (ConvertTo-UiKey 'Escape' $false) -eq 'Back')
Check 'keys: Ctrl+C quits, plain C does not' ((ConvertTo-UiKey 'C' $true) -eq 'Quit' -and (ConvertTo-UiKey 'C' $false) -eq '')
Check 'keys: character fallback' ((ConvertTo-UiKey '0' $false ([char]13)) -eq 'Enter' -and (ConvertTo-UiKey '0' $false 'q') -eq 'Quit')
Check 'keys: R asks for a rescan' ((ConvertTo-UiKey 'R' $false) -eq 'Rescan' -and (ConvertTo-UiKey '0' $false 'r') -eq 'Rescan')
$s = New-UiState
Step-State $tree $s 'Rescan' $W $H
Check 'state: R sets a rescan request and stays put' ($s.Request.Kind -eq 'rescan' -and $s.Node -eq 0)
$s = New-UiState
$allHints = Get-UiHints $s $W
$rescanHint = $allHints | Where-Object Key -eq 'R'
Step-State $tree $s 'Click' $W $H (Get-UiHit $tree $s $W $H ($rescanHint.X) ($H - 1))
Check 'click: the R hint asks for a rescan' ($s.Request.Kind -eq 'rescan')

# ---------------------------------------------------------------------------
# Files panel
# ---------------------------------------------------------------------------
$s = New-UiState
$files = Get-UiPanelFiles $tree $s 10
Check 'files: nothing highlighted lists the whole folder' ($files.Rows.Count -eq 4 -and $files.Rows[0].Path -eq 'pagefile.sys')
Check 'files: paths are relative to the current folder' (($files.Rows | ForEach-Object Path) -contains 'Home\me\Downloads\image.iso')
$s.Lit = $true; $s.Sel = 0
$files = Get-UiPanelFiles $tree $s 10
Check 'files: a highlighted folder lists only its own' ($files.Rows.Count -eq 3 -and $files.Title -eq 'Largest files in Home')
$s.Sel = 3
$files = Get-UiPanelFiles $tree $s 10
Check 'files: "(files here)" lists files directly inside' ($files.Rows.Count -eq 1 -and $files.Rows[0].Path -eq 'pagefile.sys')
$files = Get-UiPanelFiles $tree $s 0
Check 'files: no rows when there is no room' ($files.Rows.Count -eq 0)

# ---------------------------------------------------------------------------
# Drawing
# ---------------------------------------------------------------------------
function Test-Frame([string]$Name, $Tree, $State, [int]$Width, [int]$Height) {
    $screen = ConvertTo-TestScreen (Get-Frame $Tree $State $Width $Height) $Width $Height
    Check "frame ${Name}: nothing drawn outside the window" (-not $screen.Outside)
    Check "frame ${Name}: last cell of the last row is empty" ($screen.Lines[$Height - 1][$Width - 1] -eq ' ')
    Check "frame ${Name}: no cell is written twice" ($screen.Twice -eq 0) "$($screen.Twice) cells"
    return $screen
}
$s = New-UiState
$screen = Test-Frame 'top folder' $tree $s $W $H
Check 'frame: path line shows the folder and its size' ($screen.Lines[0] -like 'storage-view  C:\*' -and $screen.Lines[0] -like '*100.0% of total')
Check 'frame: a block carries its name' ($screen.Lines[2] -like ' Home*')
Check 'frame: the list has the ranked rows' ($screen.Lines[3] -like '*Home*' -and $screen.Lines[4] -like '*Windows*')
Check 'frame: small folders are in the list' (($screen.Lines -join "`n") -like '*Tiny2*')
Check 'frame: key line' ($screen.Lines[$H - 1] -like 'Up/Down move*Q quit*R rescan*')
if ($ShowScreen) { $screen.Lines | ForEach-Object { Write-Output "    |$_|" } }
$s.Node = $me; $s.Lit = $true; $s.Sel = -1
$screen = Test-Frame 'inside a folder' $tree $s $W $H
Check 'frame: the up row is first in the list' ($screen.Lines[3] -like '*.. up to Home*')
Check 'frame: detail line for the up row' ($screen.Lines[$H - 2] -like 'Up to C:\Home*')
$s.Files = $true
$screen = Test-Frame 'files panel' $tree $s $W $H
Check 'frame: files panel lists files' (($screen.Lines -join "`n") -like '*Downloads\image.iso*')
[void](Test-Frame 'smallest window' $tree (New-UiState) 60 15)
[void](Test-Frame 'long list' $long (New-UiState) 80 15)
[void](Test-Frame 'wide window' $tree (New-UiState) 200 50)
$screen = ConvertTo-TestScreen (Get-Frame $tree (New-UiState) 40 10) 40 10
Check 'frame: too-small window says so' ($screen.Lines[0] -like 'Window too small*' -and -not $screen.Outside)
# Flicker: a frame must never clear the screen, and must
# rewrite every row exactly once.
$esc = [char]27
$frame = Get-Frame $tree (New-UiState) $W $H
Check 'frame: never clears the whole screen' (-not $frame.Contains("$esc[2J"))
$homes = [regex]::Matches($frame, "$esc\[(\d+);1H")
Check 'frame: every row is rewritten once, top to bottom' (
    $homes.Count -eq $H -and (($homes | ForEach-Object { [int]$_.Groups[1].Value }) -join ',') -eq ((1..$H) -join ','))
$plainRows = ConvertTo-TestScreen $frame $W $H
$short = @($plainRows.Lines | Where-Object { $_[$W - 1] -eq ' ' }).Count
Check 'frame: every row that stops short is erased to its end' ([regex]::Matches($frame, "$esc\[K").Count -ge $short - 2 -and $short -ge 10)

# Hidden and system folders.
$marked = New-TestTree @{ Name = 'R'; Kids = @(
        @{ Name = 'plain'; Own = 5 * $GB }, @{ Name = '.hidden'; Own = 4 * $GB; Flags = 2 },
        @{ Name = 'sysdir'; Own = 3 * $GB; Flags = 6 }) }
$markedItems = Get-ViewItems $marked 0
Check 'flags: rows carry hidden and system' (($markedItems | ForEach-Object Flags) -join ',' -eq '0,2,6')
$frame = Get-Frame $marked (New-UiState) $W $H
Check 'flags: a hidden name is drawn grey' ($frame.Contains("$esc[38;5;245m.hidden$esc[0m"))
Check 'flags: a plain name is not' (-not $frame.Contains("$esc[38;5;245mplain"))
Check 'flags: a system folder has S in its swatch' ($frame -match "\x1b\[48;5;\d+m\x1b\[38;5;16mS \x1b\[0m [^\n]*sysdir")
$s = New-UiState
$s.Lit = $true; $s.Sel = 2
$screen = ConvertTo-TestScreen (Get-Frame $marked $s $W $H) $W $H
Check 'flags: detail line names them' ($screen.Lines[$H - 2] -like '*hidden   system*')

# The view of a scan that is still running: a normal tree
# whose folders carry a spinner while work is waiting in them.
$liveTree = New-TestTree @{ Name = 'X:\root'; Own = 2 * $GB; Kids = @(
        @{ Name = 'busy'; Own = 6 * $GB; Kids = @(@{ Name = 'inner'; Own = 1 * $GB }) },
        @{ Name = 'done'; Own = 4 * $GB; Flags = 2 },
        @{ Name = 'not-started' }) }
$liveTree.Mode = 'scanning'
$busyAt = Find-Node $liveTree 'busy'
$waitAt = Find-Node $liveTree 'not-started'
$liveTree.Open = @{ 0 = 2; $busyAt = 1; $waitAt = 1 }
$liveTree.Spin = 1
$liveItems = Get-ViewItems $liveTree 0
Check 'live: spinner on folders with work waiting, none on finished ones' (
    ($liveItems | ForEach-Object Label) -join ',' -eq '/ busy,  done,(files here),/ not-started')
Check 'live: rows keep the plain name too' (($liveItems | ForEach-Object Name) -join ',' -eq 'busy,done,(files here),not-started')
$liveTree.Spin = 2
$liveTree.ItemCache.Clear()
Check 'live: the spinner turns' ((Get-ViewItems $liveTree 0)[0].Label -eq '- busy')
$s = New-UiState
$screen = Test-Frame 'live scan' $liveTree $s $W $H
Check 'live: the top line says it is scanning' ($screen.Lines[0] -like '*scanning, 5 folders*so far')
$mapW = (Get-UiGeometry $W $H).MapW
$inMap = @($screen.Lines | ForEach-Object { $_.Substring(0, $mapW) }) -join "`n"
Check 'live: a block in the map shows the spinner' ($inMap -like '*- busy*')
Check 'live: a finished block shows none' ($inMap -like '*  done*' -and $inMap -notlike '*- done*')

# Moving around while the scan runs.
Check 'live: a folder with work waiting can be opened before it has anything' (Test-UiCanOpen $liveTree $waitAt)
$s = New-UiState
Step-State $liveTree $s 'Click' $W $H 3
Check 'live: opening it works, and shows that it is still scanning' ($s.Node -eq $waitAt)
$screen = ConvertTo-TestScreen (Get-Frame $liveTree $s $W $H) $W $H
Check 'live: an empty folder says it is still scanning' ($screen.Lines[$H - 2] -like 'Nothing found here yet*')
Step-State $liveTree $s 'Back' $W $H
Check 'live: Backspace goes up as usual' ($s.Node -eq 0 -and $null -eq $s.Request)
Step-State $liveTree $s 'Back' $W $H
Check 'live: Backspace at the top asks to cancel the scan' ($s.Request.Kind -eq 'cancel')
$s = New-UiState
Step-State $liveTree $s 'Files' $W $H
Check 'live: F waits for the scan' (-not $s.Files -and $s.Message -like 'The largest-files list*')
Step-State $liveTree $s 'Rescan' $W $H
Check 'live: R waits for the scan' ($null -eq $s.Request -and $s.Message -like 'Already scanning*')

# The highlight follows its folder when the rows re-sort.
$s = New-UiState
$s.Lit = $true; $s.Sel = 1
Save-UiSelection $liveTree $s
Check 'selection: remembers the folder' ($s.SelNode -eq (Find-Node $liveTree 'done'))
$liveTree.Nodes[$waitAt].Size = 50 * $GB
$liveTree.Nodes[$waitAt].Files = 9
$liveTree.ItemCache.Clear()
Check 'selection: the rows did re-sort' ((Get-ViewItems $liveTree 0)[0].Name -eq 'not-started')
Restore-UiSelection $liveTree $s
Check 'selection: the highlight is still on that folder' ((Get-ViewItems $liveTree 0)[$s.Sel].Name -eq 'done')
$rowsNow = Get-ViewItems $liveTree 0
for ($i = 0; $i -lt $rowsNow.Count; $i++) { if ($rowsNow[$i].Kind -eq 'files') { $s.Sel = $i } }
Save-UiSelection $liveTree $s
Check 'selection: the files row is remembered as such' ($s.SelNode -eq -1)
$s.Sel = 0
Restore-UiSelection $liveTree $s
Check 'selection: and found again' ((Get-ViewItems $liveTree 0)[$s.Sel].Kind -eq 'files')
# A highlighted folder that drops off the list: it had work
# waiting but turned out to be empty.
$fading = New-TestTree @{ Name = 'R'; Kids = @(@{ Name = 'kept'; Own = 5 * $GB }, @{ Name = 'empty-one' }, @{ Name = 'empty-two' }) }
$fading.Mode = 'scanning'
$fading.Spin = 0
$e1 = Find-Node $fading 'empty-one'
$e2 = Find-Node $fading 'empty-two'
$fading.Open = @{ 0 = 2; $e1 = 1; $e2 = 1 }
$s = New-UiState
$s.Lit = $true; $s.Sel = 2
Save-UiSelection $fading $s
$fading.Open = @{ 0 = 0; $e1 = 0; $e2 = 0 }
$fading.ItemCache.Clear()
Restore-UiSelection $fading $s
Check 'selection: when the highlighted row vanishes the highlight moves to a row that exists' (
    (Get-ViewItems $fading 0).Count -eq 1 -and $s.Sel -eq 0 -and $s.SelNode -eq (Find-Node $fading 'kept'))
$screen = Test-Frame 'row vanished' $fading $s $W $H
Check 'selection: and the screen still draws' ($screen.Lines[$H - 2] -like '*kept*')
$fading.Nodes[(Find-Node $fading 'kept')].Files = 0
$fading.Nodes[0].Files = 0
$fading.ItemCache.Clear()
Restore-UiSelection $fading $s
[void](Test-Frame 'every row vanished' $fading $s $W $H)
Check 'selection: an emptied list leaves a valid selection' ($s.Sel -eq 0)

$s = New-UiState
Select-UiFolder $liveTree $s 'done' $W $H
Check 'selection: a folder can be picked by name, spinner or not' ((Get-ViewItems $liveTree 0)[$s.Sel].Name -eq 'done')
Select-UiFolder $liveTree $s 'busy' $W $H
Check 'selection: and one with a spinner' ((Get-ViewItems $liveTree 0)[$s.Sel].Name -eq 'busy')

# Links, and folders on another filesystem: listed, never
# counted, and followed only when opened.
# Paths in the style of the machine the tests run on.
$topName = if ($IsWindows) { 'C:\' } else { '/' }
$abs = { $topName + ($args -join [System.IO.Path]::DirectorySeparatorChar) }
$elsewhere = if ($IsWindows) { 'D:\elsewhere' } else { '/elsewhere' }
$linky = New-TestTree @{ Name = $topName; Kids = @(
        @{ Name = 'real'; Own = 5 * $GB; Kids = @(
                @{ Name = 'deep'; Own = 1 * $GB; Kids = @(@{ Name = 'deeper'; Own = 1 * $GB }) },
                @{ Name = 'near-link'; Flags = 8; Link = 'deep' },
                @{ Name = 'slash-link'; Flags = 8; Link = ($elsewhere + [System.IO.Path]::DirectorySeparatorChar) }) },
        @{ Name = 'inside-link'; Flags = 8; Link = (& $abs 'real' 'deep') },
        @{ Name = 'leaf-link'; Flags = 8; Link = (& $abs 'real' 'deep' 'deeper') },
        @{ Name = 'outside-link'; Flags = 8; Link = $elsewhere },
        @{ Name = 'rel-link'; Flags = 8; Link = 'real' },
        @{ Name = 'other-disk'; Flags = 16 }) }
$linky.Sep = [string][System.IO.Path]::DirectorySeparatorChar
$realAt = Find-Node $linky 'real'
$deepAt = Find-Node $linky 'deep'
$deeperAt = Find-Node $linky 'deeper'
$rows = Get-ViewItems $linky 0
Check 'links: listed after the real folders, with where they point' (
    ($rows | ForEach-Object Label) -join '|' -eq "real|inside-link -> $(& $abs 'real' 'deep')|leaf-link -> $(& $abs 'real' 'deep' 'deeper')|other-disk (another filesystem)|outside-link -> $elsewhere|rel-link -> real")
Check 'links: they add nothing to the total' ($linky.Nodes[0].Size -eq 7 * $GB -and ($rows | Where-Object Kind -eq 'link' | Measure-Object Size -Sum).Sum -eq 0)
$rowOf = { param($name) for ($i = 0; $i -lt $rows.Count; $i++) { if ($rows[$i].Name -eq $name) { return $i } }; -1 }
$frame = Get-Frame $linky (New-UiState) $W $H
Check 'links: the name is yellow and the size column says link' ($frame -match "link  \x1b\[38;5;220minside-link -> ")
Check 'links: a real folder is not yellow' ($frame -notmatch "\x1b\[38;5;220mreal")
[void](Test-Frame 'links' $linky (New-UiState) $W $H)
Check 'links: a path is found whatever its case' ($IsLinux -or (Find-UiNodeByPath $linky (& $abs 'REAL' 'Deep').ToLowerInvariant()) -eq $deepAt)
Check 'links: the top folder is found' ((Find-UiNodeByPath $linky $topName) -eq 0 -and (Find-UiNodeByPath $linky (& $abs 'real' 'deep')) -eq $deepAt)
Check 'links: a path outside the scan is not found' ((Find-UiNodeByPath $linky $elsewhere) -eq -1 -and (Find-UiNodeByPath $linky (& $abs 'real' 'nope')) -eq -1)
$s = New-UiState
Step-State $linky $s 'Click' $W $H (& $rowOf 'inside-link')
Check 'links: opening one that points inside the scan goes there' ($s.Node -eq $deepAt -and $null -eq $s.Request -and $s.Message -like 'Followed the link*')
$s = New-UiState
Step-State $linky $s 'Click' $W $H (& $rowOf 'rel-link')
Check 'links: a relative target is taken from the link''s own folder' ($s.Node -eq $realAt)
# The same name "deep" exists only under "real", so this one
# tells the link's own folder apart from the top folder.
$inReal = Get-ViewItems $linky $realAt
$s = New-UiState
$s.Node = $realAt
for ($i = 0; $i -lt $inReal.Count; $i++) { if ($inReal[$i].Name -eq 'near-link') { Step-State $linky $s 'Click' $W $H $i } }
Check 'links: a relative target in a nested folder resolves beside the link' ($s.Node -eq $deepAt)
$s = New-UiState
$s.Node = $realAt
for ($i = 0; $i -lt $inReal.Count; $i++) { if ($inReal[$i].Name -eq 'slash-link') { Step-State $linky $s 'Click' $W $H $i } }
Check 'links: a target ending in a separator is asked for without it' ($s.Request.Kind -eq 'scan' -and $s.Request.Path -eq $elsewhere) "$($s.Request.Path)"
$s = New-UiState
Step-State $linky $s 'Click' $W $H (& $rowOf 'leaf-link')
Check 'links: a target with nothing to open is shown highlighted in its folder' (
    $s.Node -eq $deepAt -and $s.Lit -and (Get-ViewItems $linky $deepAt)[$s.Sel].Index -eq $deeperAt)
$s = New-UiState
Step-State $linky $s 'Click' $W $H (& $rowOf 'outside-link')
Check 'links: one that points outside the scan asks for a scan of the target' ($s.Node -eq 0 -and $s.Request.Kind -eq 'scan' -and $s.Request.Path -eq $elsewhere)
$s = New-UiState
Step-State $linky $s 'Click' $W $H (& $rowOf 'other-disk')
Check 'links: a folder on another filesystem asks for a scan of itself' ($s.Request.Kind -eq 'scan' -and $s.Request.Path -eq (& $abs 'other-disk'))
$s = New-UiState
$s.Lit = $true; $s.Sel = (& $rowOf 'inside-link')
$screen = ConvertTo-TestScreen (Get-Frame $linky $s $W $H) $W $H
Check 'links: the detail line says what it is' ($screen.Lines[$H - 2] -like "$(& $abs 'inside-link') -> $(& $abs 'real' 'deep')   link, not followed or counted*")

# The folder names in the top line can be clicked.
$s = New-UiState
$s.Node = $deeperAt
$crumbs = Get-UiCrumbs $linky $s $W
Check 'crumbs: the path, one part per folder' ($crumbs.Text -eq "$topName > real > deep > deeper" -and $crumbs.Parts.Count -eq 4)
$screen = ConvertTo-TestScreen (Get-Frame $linky $s $W $H) $W $H
$named = $true
foreach ($part in $crumbs.Parts) {
    if ($screen.Lines[0].Substring($part.X, $part.Length) -ne $linky.Nodes[$part.Node].Name) { $named = $false }
}
Check 'crumbs: each part sits exactly where its name is drawn' $named
$realPart = $crumbs.Parts | Where-Object Node -eq $realAt
$hit = Get-UiHit $linky $s $W $H ($realPart.X + 1) 0
Check 'crumbs: a click on a name finds that folder' ($hit -eq -100 - $realAt)
Check 'crumbs: a click between names finds nothing' ((Get-UiHit $linky $s $W $H ($realPart.X - 2) 0) -eq -1)
Step-State $linky $s 'Click' $W $H $hit
Check 'crumbs: it goes there, pointing at the folder on the way back' ($s.Node -eq $realAt -and (Get-ViewItems $linky $realAt)[$s.Sel].Index -eq $deepAt)
$s.Node = $deeperAt
Step-State $linky $s 'Click' $W $H (-100)
Check 'crumbs: the first name goes to the top folder' ($s.Node -eq 0 -and (Get-ViewItems $linky 0)[$s.Sel].Index -eq $realAt)
$longTree = New-TestTree @{ Name = 'C:\a-rather-long-top-folder-name'; Kids = @(@{ Name = 'second-level-with-a-long-name'; Own = 1 * $GB; Kids = @(
                @{ Name = 'third-level-also-quite-long'; Own = 1 * $GB; Kids = @(@{ Name = 'fourth'; Own = 1 * $GB }) }) }) }
$s = New-UiState
$s.Node = Find-Node $longTree 'fourth'
$crumbs = Get-UiCrumbs $longTree $s 70
$screen = ConvertTo-TestScreen (Get-Frame $longTree $s 70 $H) 70 $H
$named = $crumbs.Text.StartsWith('..')
foreach ($part in $crumbs.Parts) {
    $want = [string]$longTree.Nodes[$part.Node].Name
    if (-not $want.EndsWith($screen.Lines[0].Substring($part.X, $part.Length))) { $named = $false }
}
Check 'crumbs: when the path is cut short the parts still match the screen' ($named -and $crumbs.Parts.Count -ge 2 -and -not $screen.Outside)
# A window so narrow the path has next to no room: nothing in
# it can be clicked, and nothing is mistaken for a name.
$longTree.Mode = 'scanning'
$longTree.Open = @{}
$longTree.Spin = 0
$tight = Get-UiCrumbs $longTree $s 60
$room = 60 - (Get-UiTopRight $longTree $s).Length - 16
Check 'crumbs: with no room for the path there is nothing to click' ($room -ge 3 -or $tight.Parts.Count -eq 0) "room $room"
[void](Test-Frame 'narrow, scanning' $longTree $s 60 $H)
$longTree.Mode = 'folders'

# The zoom animation.
$s = New-UiState
$slot = Get-UiZoomRect $tree $s $W $H $homeDir
$geoZ = Get-UiGeometry $W $H
$fullMap = [pscustomobject]@{ X = 0; Y = 0; W = $geoZ.MapW; H = $geoZ.MapH }
Check 'zoom: a folder with a block has a rectangle' ($null -ne $slot -and $slot.W -ge 1 -and $slot.H -ge 1)
Check 'zoom: a folder folded into the grey block has none' ($null -eq (Get-UiZoomRect $tree $s $W $H (Find-Node $tree 'Tiny1')))
$grow = Get-UiZoomSteps $slot $fullMap 6
Check 'zoom: six steps, the last one fills the map' (
    $grow.Count -eq 6 -and $grow[5].X -eq 0 -and $grow[5].Y -eq 0 -and $grow[5].W -eq $geoZ.MapW -and $grow[5].H -eq $geoZ.MapH)
$growing = $true
for ($k = 1; $k -lt $grow.Count; $k++) { if ($grow[$k].W * $grow[$k].H -lt $grow[$k - 1].W * $grow[$k - 1].H) { $growing = $false } }
Check 'zoom: it only ever grows on the way in' $growing
$shrink = Get-UiZoomSteps $fullMap $slot 6
Check 'zoom: on the way out it ends on the folder block' ($shrink[5].X -eq $slot.X -and $shrink[5].Y -eq $slot.Y -and $shrink[5].W -eq $slot.W -and $shrink[5].H -eq $slot.H)
# A block hue appears once per list row (its swatch) and once
# per block row in the map. While zooming the map is grey, so
# only the list's uses remain.
$hueUse = "\x1b\[48;5;(67|107|173|139|73|179|167|103)m"
$listRows = (Get-ViewItems $tree 0).Count
$foldAt = Get-FoldStart (Get-ViewItems $tree 0) $tree.Nodes[0].Size
$normalUses = [regex]::Matches((Get-Frame $tree $s $W $H), $hueUse).Count
Check 'zoom: a normal frame does colour the map' ($normalUses -gt $foldAt + 10)
# Home is the first block, so its colour is the first hue, 67.
# In a zoom frame that colour is used once per row of the
# moving rectangle, plus once for Home's swatch in the list.
# Every other block is grey.
Check 'zoom: the rectangle knows its folder colour' ($slot.Hue -eq 67)
$allInside = $true
$allGrey = $true
$noneTwice = $true
$keepsColour = $true
foreach ($rect in @($grow) + @($shrink)) {
    $zoomFrame = Get-Frame $tree $s $W $H @{ Rect = $rect; Label = 'Home'; Text = '59.0 GB'; Hue = $slot.Hue }
    $zs = ConvertTo-TestScreen $zoomFrame $W $H
    if ($zs.Outside -or $zs.Lines[$H - 1][$W - 1] -ne ' ') { $allInside = $false }
    if ($zs.Twice -ne 0) { $noneTwice = $false }
    $own = [regex]::Matches($zoomFrame, "\x1b\[48;5;67m").Count
    if ($own -ne $rect.H + 1) { $keepsColour = $false }
    if ([regex]::Matches($zoomFrame, $hueUse).Count - $own -ne $foldAt - 1) { $allGrey = $false }
}
Check 'zoom: every frame stays inside the window' $allInside
Check 'zoom: the zoomed folder keeps its own colour in every frame' $keepsColour
Check 'zoom: every other block is grey in every frame' $allGrey
Check 'zoom: no cell is drawn twice in any frame' $noneTwice
$edge = Get-UiZoomSteps ([pscustomobject]@{ X = $geoZ.MapW - 7; Y = $geoZ.MapH - 3; W = 7; H = 3 }) $fullMap 6
$fits = $true
foreach ($rect in $edge) { if ($rect.X -lt 0 -or $rect.Y -lt 0 -or $rect.X + $rect.W -gt $geoZ.MapW -or $rect.Y + $rect.H -gt $geoZ.MapH) { $fits = $false } }
Check 'zoom: steps from a corner block never leave the map' $fits
$mid = ConvertTo-TestScreen (Get-Frame $tree $s $W $H @{ Rect = $grow[2]; Label = 'Home'; Text = '59.0 GB'; Hue = $slot.Hue }) $W $H
Check 'zoom: the growing rectangle carries the folder name and size' (
    $mid.Lines[2 + $grow[2].Y].Substring($grow[2].X) -like ' Home*' -and $mid.Lines[3 + $grow[2].Y].Substring($grow[2].X) -like ' 59.0 GB*')
Check 'zoom: the list is still there' ($mid.Lines[3] -like '*Home*' -and $mid.Lines[4] -like '*Windows*')

$emptyTree = New-TestTree @{ Name = 'R' }
[void](Test-Frame 'empty folder' $emptyTree (New-UiState) $W $H)

# ---------------------------------------------------------------------------
# The scan: threads, reuse, cancel
# ---------------------------------------------------------------------------

# Everything a scan found, as sorted text, so two scans can be
# compared whatever order their folders came back in.
function Get-ScanPrint($Scan) {
    $lines = [System.Collections.Generic.List[string]]::new()
    for ($i = 0; $i -lt $Scan.Nodes.Count; $i++) {
        $parts = [System.Collections.Generic.List[string]]::new()
        for ($k = $i; $k -gt 0; $k = $Scan.Nodes[$k].Parent) { $parts.Insert(0, $Scan.Nodes[$k].Name) }
        $n = $Scan.Nodes[$i]
        $kids = if ($Scan.Children.ContainsKey($i)) { $Scan.Children[$i].Count } else { 0 }
        $lines.Add("folder /$($parts -join '/') own=$($n.OwnSize)/$($n.OwnFiles) total=$($n.Size)/$($n.Files) depth=$($n.Depth) kids=$kids")
    }
    foreach ($key in $Scan.ExtSize.Keys) { $lines.Add("type $key $($Scan.ExtSize[$key])/$($Scan.ExtFiles[$key])") }
    for ($k = 0; $k -lt $Scan.AllSize.Count; $k++) {
        $lines.Add("big-file in-folder=$($Scan.Nodes[$Scan.AllNode[$k]].Name) $($Scan.AllName[$k]) $($Scan.AllSize[$k])")
    }
    $lines.Sort([System.StringComparer]::Ordinal)
    for ($k = 0; $k -lt $Scan.BigSize.Count; $k++) { $lines.Add("top $k $($Scan.BigPath[$k]) $($Scan.BigSize[$k])") }
    $lines.Add("skipped $($Scan.Skipped)")
    return ($lines -join "`n")
}

$scanRoot = Join-Path ([System.IO.Path]::GetFullPath([System.IO.Path]::GetTempPath())) "storage-view-scan-$PID"
try {
    # 4 x 5 x 3 folders with files of different sizes and
    # types, two files over 1 MB, and two files of equal size.
    $n = 0
    foreach ($a in 1..4) {
        foreach ($b in 1..5) {
            foreach ($c in 1..3) {
                $dir = Join-Path $scanRoot "top$a\mid$b\leaf$c"
                [void](New-Item -ItemType Directory -Force $dir)
                $n++
                [System.IO.File]::WriteAllBytes((Join-Path $dir "f$n.dat"), [byte[]]::new($n * 100))
                if ($n % 4 -eq 0) { [System.IO.File]::WriteAllBytes((Join-Path $dir 'notes.TXT'), [byte[]]::new(50)) }
            }
            [System.IO.File]::WriteAllBytes((Join-Path $scanRoot "top$a\mid$b\here.log"), [byte[]]::new(7))
        }
    }
    [System.IO.File]::WriteAllBytes((Join-Path $scanRoot 'top2\big-one.bin'), [byte[]]::new(1200000))
    [System.IO.File]::WriteAllBytes((Join-Path $scanRoot 'top3\mid1\big-two.bin'), [byte[]]::new(1100000))
    # The tie: this path sorts before top4\tie-a.x but sits one
    # level deeper, so a breadth-first walk meets it second.
    [System.IO.File]::WriteAllBytes((Join-Path $scanRoot 'top1\mid1\tie-b.x'), [byte[]]::new(900000))
    [System.IO.File]::WriteAllBytes((Join-Path $scanRoot 'top4\tie-a.x'), [byte[]]::new(900000))
    [void](New-Item -ItemType Directory -Force (Join-Path $scanRoot 'top1\empty\deeper'))

    # SplitAt far above the folder count keeps it on one
    # thread; SplitAt 2 hands almost everything to the workers.
    $one = Get-SvScan $scanRoot $true 2 3 $null 1 100000
    $print = Get-ScanPrint $one
    Check 'scan: finds every folder and file' ($one.Nodes.Count -eq 87 -and $one.Nodes[0].Files -eq 99) "$($one.Nodes.Count) folders, $($one.Nodes[0].Files) files"
    Check 'scan: keeps files of 1 MB or more' ($one.AllSize.Count -eq 2)
    foreach ($threads in 1, 3, 8) {
        $many = Get-SvScan $scanRoot $true 2 3 $null $threads 2
        Check "scan: $threads thread(s) through the workers gives the same result" ((Get-ScanPrint $many) -ceq $print)
    }
    $tie = Get-SvScan $scanRoot $false 2 3 $null 3 2
    Check 'scan: equal sizes at the cut-off go to the path that sorts first' (
        $tie.BigPath.Count -eq 3 -and $tie.BigPath[2] -eq (Join-Path 'top1' 'mid1' 'tie-b.x') -and $one.BigPath[2] -eq $tie.BigPath[2]) ($tie.BigPath -join ', ')
    # A budget of 5 folders makes every worker hand work back
    # many times over.
    foreach ($threads in 1, 3) {
        $handed = Get-SvScan $scanRoot $true 2 3 $null $threads 2 $null 5
        Check "scan: workers handing folders back, $threads thread(s), same result" ((Get-ScanPrint $handed) -ceq $print)
    }
    $order = $true
    for ($i = 1; $i -lt $handed.Nodes.Count; $i++) {
        $parent = $handed.Nodes[$i].Parent
        if ($parent -ge $i -or $handed.Nodes[$i].Depth -ne $handed.Nodes[$parent].Depth + 1) { $order = $false }
    }
    Check 'scan: every folder sits after its parent, one level deeper' $order
    $shallow = Get-SvScan $scanRoot $false 1 3 $null 3 2
    Check 'scan: report mode keeps children only down to -Depth' (@($shallow.Children.Keys).Count -eq 1 -and $shallow.Children.ContainsKey(0))
    Check 'scan: a cancelled scan returns nothing' ($null -eq (Get-SvScan $scanRoot $true 2 3 { param($count) $true } 3 2))
    $ticks = 0
    $null = Get-SvScan $scanRoot $true 2 3 { param($count, $session) $script:ticks++; $false } 3 2 $null 5
    Check 'scan: progress is reported while workers run' ($ticks -ge 1)

    # The same scan taken one step at a time, the way the view
    # runs it. After every step the tree so far must add up.
    $session = New-SvScanSession $scanRoot $true 2 3 3 2 $null 5
    $steps = 0
    $addsUp = $true
    $neverNegative = $true
    $sawWaiting = $false
    while (-not $session.Done -and $steps -lt 20000) {
        $steps++
        if (-not (Step-SvScan $session)) { Start-Sleep -Milliseconds 2; continue }
        $sum = [long[]]::new($session.Nodes.Count)
        $files = [long[]]::new($session.Nodes.Count)
        for ($i = $session.Nodes.Count - 1; $i -ge 0; $i--) {
            $n = $session.Nodes[$i]
            $sum[$i] += $n.OwnSize; $files[$i] += $n.OwnFiles
            if ($sum[$i] -ne $n.Size -or $files[$i] -ne $n.Files) { $addsUp = $false }
            if ($i -gt 0) { $sum[$n.Parent] += $sum[$i]; $files[$n.Parent] += $files[$i] }
        }
        foreach ($key in @($session.Open.Keys)) {
            if ($session.Open[$key] -lt 0) { $neverNegative = $false }
            if ($session.Open[$key] -gt 0) { $sawWaiting = $true }
        }
    }
    Check 'session: it finishes' ($session.Done -and -not $session.Stopped)
    Check 'session: after every step each folder equals its files plus its sub-folders' $addsUp
    Check 'session: the waiting counts never go below zero' $neverNegative
    Check 'session: folders were seen waiting along the way' $sawWaiting
    $left = @($session.Open.Keys | Where-Object { $session.Open[$_] -ne 0 }).Count
    Check 'session: nothing is left waiting at the end' ($left -eq 0)
    Check 'session: stepped to the end, it gives the same result' ((Get-ScanPrint (Complete-SvScan $session)) -ceq $print)

    # Priority: with a folder in view, its sub-folders are
    # scanned before anything else is taken off the queue.
    $session = New-SvScanSession $scanRoot $true 2 3 1 2 $null 1
    $focus = -1
    for ($i = 1; $i -lt $session.Nodes.Count; $i++) { if ($session.Nodes[$i].Name -eq 'top3' -and $session.Nodes[$i].Parent -eq 0) { $focus = $i } }
    Set-SvScanFocus $session $focus
    $guard = 0
    while (-not $session.Done -and [int]$session.Open[$focus] -gt 0 -and $guard -lt 20000) {
        $guard++
        if (-not (Step-SvScan $session)) { Start-Sleep -Milliseconds 2 }
    }
    $inFocus = 0
    $outside = 0
    for ($i = 1; $i -lt $session.Nodes.Count; $i++) {
        if ($session.Nodes[$i].Depth -lt 2) { continue }
        if (Test-SvUnder $session $i $focus) { $inFocus++ } else { $outside++ }
    }
    Check 'focus: the folder in view was found in full' ($inFocus -eq 20 -and [int]$session.Open[$focus] -eq 0) "$inFocus folders"
    Check 'focus: the others waited meanwhile' (-not $session.Done -and $outside -le 12) "$outside folders found outside it"
    Set-SvScanFocus $session 0
    while (-not $session.Done) { if (-not (Step-SvScan $session)) { Start-Sleep -Milliseconds 2 } }
    Check 'focus: afterwards the rest is scanned, same result as ever' ((Get-ScanPrint (Complete-SvScan $session)) -ceq $print)

    # Changing what is in view half-way through must not lose
    # or repeat anything.
    $session = New-SvScanSession $scanRoot $true 2 3 3 2 $null 2
    $turn = 0
    while (-not $session.Done) {
        $turn++
        Set-SvScanFocus $session ($turn % $session.Nodes.Count)
        if (-not (Step-SvScan $session)) { Start-Sleep -Milliseconds 1 }
    }
    Check 'focus: jumping between folders during the scan changes nothing in the result' ((Get-ScanPrint (Complete-SvScan $session)) -ceq $print)

    $session = New-SvScanSession $scanRoot $true 2 3 3 2 $null 5
    [void](Step-SvScan $session)
    Stop-SvScan $session
    Check 'session: a stopped scan is done and holds no threads' ($session.Done -and $session.Stopped -and $null -eq $session.Pool -and $session.Running.Count -eq 0)
    if ($IsWindows) {
        $secret = Join-Path $scanRoot 'top4\mid5'
        (Get-Item -LiteralPath $secret).Attributes = 'Directory, Hidden, System'
        $flagged = Get-SvScan $scanRoot $true 2 3 $null 3 2
        $hit = $flagged.Nodes | Where-Object { $_.Name -eq 'mid5' -and $_.Flags -eq 6 }
        $plain = @($flagged.Nodes | Where-Object { $_.Flags -ne 0 }).Count
        Check 'scan: hidden and system folders are flagged, others are not' ($null -ne $hit -and $plain -eq 1)
        (Get-Item -LiteralPath $secret -Force).Attributes = 'Directory'
    }

    # Reuse: scan a sub-folder, then change the disk under it.
    # A scan of the parent that reuses the earlier result must
    # not see the change; a fresh scan must.
    $sub = Join-Path $scanRoot 'top2'
    $known = New-SvPathMap
    $known[$sub] = Get-SvScan $sub $true 2 3 $null 3 2
    [System.IO.File]::WriteAllBytes((Join-Path $sub 'mid1\added-later.dat'), [byte[]]::new(4321))
    $reused = Get-SvScan $scanRoot $true 2 3 $null 3 2 $known
    Check 'scan: reusing an earlier scan gives the same tree as before' ((Get-ScanPrint $reused) -ceq $print)
    # Stepping with a reused folder in the tree: the totals
    # must add up after every step here too.
    $session = New-SvScanSession $scanRoot $true 2 3 3 2 $known 5
    $addsUp = $true
    $neverNegative = $true
    while (-not $session.Done) {
        if (-not (Step-SvScan $session)) { Start-Sleep -Milliseconds 2; continue }
        $sum = [long[]]::new($session.Nodes.Count)
        for ($i = $session.Nodes.Count - 1; $i -ge 0; $i--) {
            $n = $session.Nodes[$i]
            $sum[$i] += $n.OwnSize
            if ($sum[$i] -ne $n.Size) { $addsUp = $false }
            if ($i -gt 0) { $sum[$n.Parent] += $sum[$i] }
        }
        foreach ($key in @($session.Open.Keys)) { if ($session.Open[$key] -lt 0) { $neverNegative = $false } }
    }
    Check 'session: with a reused folder, totals add up after every step' ($addsUp -and $neverNegative)
    Check 'session: and nothing is left waiting' (@($session.Open.Keys | Where-Object { $session.Open[$_] -ne 0 }).Count -eq 0)
    Check 'session: and the result is the same tree' ((Get-ScanPrint (Complete-SvScan $session)) -ceq $print)
    $session = New-SvScanSession $scanRoot $true 2 3 3 2 $known 5
    $reusedAt = -1
    for ($i = 1; $i -lt $session.Nodes.Count; $i++) { if ($session.Nodes[$i].Name -eq 'top2' -and $session.Nodes[$i].Parent -eq 0) { $reusedAt = $i } }
    Check 'scan: a reused folder is there at full size before any worker has run' (
        $reusedAt -gt 0 -and $session.Nodes[$reusedAt].Size -eq $known[$sub].Nodes[0].Size -and [int]$session.Open[$reusedAt] -eq 0)
    Stop-SvScan $session
    $freshScan = Get-SvScan $scanRoot $true 2 3 $null 3 2
    Check 'scan: a fresh scan sees the new file' ($freshScan.Nodes[0].Files -eq 100 -and $freshScan.Nodes[0].Size -eq $one.Nodes[0].Size + 4321)
    $knownUpper = New-SvPathMap
    $knownUpper[$sub.ToUpperInvariant()] = $known[$sub]
    if (-not $IsLinux) {
        $reused = Get-SvScan $scanRoot $true 2 3 $null 3 2 $knownUpper
        Check 'scan: reuse matches paths without regard to case' ($reused.Nodes[0].Files -eq 99)
    }

    # A link on disk (a junction, which needs no special rights).
    if ($IsWindows) {
        $plainScan = Get-SvScan $scanRoot $true 2 3 $null 3 2
        $linkAt = Join-Path $scanRoot 'top4\link-to-top1'
        [void](New-Item -ItemType Junction -Path $linkAt -Target (Join-Path $scanRoot 'top1'))
        try {
            $linked = Get-SvScan $scanRoot $true 2 3 $null 3 2
            $at = -1
            for ($i = 0; $i -lt $linked.Nodes.Count; $i++) { if ($linked.Nodes[$i].Name -eq 'link-to-top1') { $at = $i } }
            $below = @($linked.Nodes | Where-Object { $_.Parent -eq $at }).Count
            Check 'scan: a link is recorded with where it points' ($at -gt 0 -and ($linked.Nodes[$at].Flags -band 8) -and $linked.Nodes[$at].Link -eq (Join-Path $scanRoot 'top1'))
            Check 'scan: a link is not walked and adds nothing' ($below -eq 0 -and $linked.Nodes[$at].Size -eq 0 -and $linked.Nodes[0].Size -eq $plainScan.Nodes[0].Size -and $linked.Nodes[0].Files -eq $plainScan.Nodes[0].Files)
            $linkTree = New-SvTree $linked
            $top4At = $linked.Nodes[$at].Parent
            $rowsIn4 = Get-ViewItems $linkTree $top4At
            $s = New-UiState
            $s.Node = $top4At
            for ($i = 0; $i -lt $rowsIn4.Count; $i++) { if ($rowsIn4[$i].Name -eq 'link-to-top1') { Step-State $linkTree $s 'Click' $W $H $i } }
            Check 'scan: opening the link in the view lands on the real folder' ($linkTree.Nodes[$s.Node].Name -eq 'top1' -and $linkTree.Nodes[$s.Node].Parent -eq 0)
            $loop = Join-Path $scanRoot 'top1\mid1\back-to-root'
            [void](New-Item -ItemType Junction -Path $loop -Target $scanRoot)
            $looped = Get-SvScan $scanRoot $true 2 3 $null 3 2
            Check 'scan: a link back to the top folder does not loop' ($looped.Nodes[0].Files -eq $plainScan.Nodes[0].Files)
            [System.IO.Directory]::Delete($loop)
        } finally {
            if (Test-Path -LiteralPath $linkAt) { [System.IO.Directory]::Delete($linkAt) }
        }
    }
    # Symbolic links, where they can be made without special
    # rights: to a folder (absolute and relative), back to the
    # top (a loop), and to a file.
    if (-not $IsWindows) {
        $plainScan = Get-SvScan $scanRoot $true 2 3 $null 3 2
        $made = @(
            [System.IO.Directory]::CreateSymbolicLink((Join-Path $scanRoot 'top4/abs-link'), (Join-Path $scanRoot 'top1')).FullName
            [System.IO.Directory]::CreateSymbolicLink((Join-Path $scanRoot 'top4/rel-link'), '../top2').FullName
            [System.IO.Directory]::CreateSymbolicLink((Join-Path $scanRoot 'top1/mid1/loop'), $scanRoot).FullName
            [System.IO.File]::CreateSymbolicLink((Join-Path $scanRoot 'top4/file-link'), (Join-Path $scanRoot 'top2/big-one.bin')).FullName
        )
        try {
            $linked = Get-SvScan $scanRoot $true 2 3 $null 3 2
            $byName = @{}
            for ($i = 0; $i -lt $linked.Nodes.Count; $i++) { $byName[$linked.Nodes[$i].Name] = $i }
            Check 'scan: symlinks to folders are recorded with their targets' (
                ($linked.Nodes[$byName['abs-link']].Flags -band 8) -and $linked.Nodes[$byName['abs-link']].Link -eq (Join-Path $scanRoot 'top1') -and
                ($linked.Nodes[$byName['rel-link']].Flags -band 8) -and $linked.Nodes[$byName['rel-link']].Link -eq '../top2' -and
                ($linked.Nodes[$byName['loop']].Flags -band 8))
            $walkedInto = @($linked.Nodes | Where-Object { $_.Parent -in $byName['abs-link'], $byName['rel-link'], $byName['loop'] }).Count
            Check 'scan: no symlink is walked, the loop included' ($walkedInto -eq 0)
            $extra = $linked.Nodes[0].Size - $plainScan.Nodes[0].Size
            Check 'scan: a symlink to a file counts as the link, not the file it points to' (
                $linked.Nodes[0].Files -eq $plainScan.Nodes[0].Files + 1 -and $extra -ge 0 -and $extra -lt 4096) "extra bytes: $extra"
            $linkTree = New-SvTree $linked
            $top4At = $linked.Nodes[$byName['rel-link']].Parent
            $rowsIn4 = Get-ViewItems $linkTree $top4At
            $s = New-UiState
            $s.Node = $top4At
            for ($i = 0; $i -lt $rowsIn4.Count; $i++) { if ($rowsIn4[$i].Name -eq 'rel-link') { Step-State $linkTree $s 'Click' $W $H $i } }
            Check 'scan: following the relative symlink in the view lands on the real folder' ($linkTree.Nodes[$s.Node].Name -eq 'top2' -and $linkTree.Nodes[$s.Node].Parent -eq 0)
        } finally {
            foreach ($path in $made) { [System.IO.File]::Delete($path) }
        }
    }
    # Another filesystem deep in the tree, met by a worker.
    $deepMount = [System.Collections.Generic.HashSet[string]]::new([string[]]@((Join-Path $scanRoot 'top3' 'mid2')))
    $whole = Get-SvScan $scanRoot $true 2 3 $null 3 2
    $session = New-SvScanSession $scanRoot $true 2 3 3 2 $null 5 $deepMount
    while (-not $session.Done) { if (-not (Step-SvScan $session)) { Start-Sleep -Milliseconds 2 } }
    $fencedDeep = Complete-SvScan $session
    $m2 = -1
    for ($i = 0; $i -lt $fencedDeep.Nodes.Count; $i++) {
        $n = $fencedDeep.Nodes[$i]
        if ($n.Name -eq 'mid2' -and $n.Parent -gt 0 -and $fencedDeep.Nodes[$n.Parent].Name -eq 'top3') { $m2 = $i }
    }
    $m2Whole = ($whole.Nodes | Where-Object { $_.Name -eq 'mid2' -and $_.Parent -gt 0 -and $whole.Nodes[$_.Parent].Name -eq 'top3' }).Size
    Check 'scan: a worker also stops at another filesystem' (
        $m2 -gt 0 -and ($fencedDeep.Nodes[$m2].Flags -band 16) -and $fencedDeep.Nodes[$m2].Size -eq 0 -and
        $fencedDeep.Nodes[0].Size -eq $whole.Nodes[0].Size - $m2Whole -and $m2Whole -gt 0)

    # Another filesystem inside the tree, as the scan sees it
    # on Linux or macOS: listed, not walked.
    $mounts = [System.Collections.Generic.HashSet[string]]::new([string[]]@((Join-Path $scanRoot 'top3')))
    $before = Get-SvScan $scanRoot $true 2 3 $null 3 2
    $session = New-SvScanSession $scanRoot $true 2 3 3 2 $null 5 $mounts
    while (-not $session.Done) { if (-not (Step-SvScan $session)) { Start-Sleep -Milliseconds 2 } }
    $fenced = Complete-SvScan $session
    $t3 = -1
    for ($i = 0; $i -lt $fenced.Nodes.Count; $i++) { if ($fenced.Nodes[$i].Name -eq 'top3' -and $fenced.Nodes[$i].Parent -eq 0) { $t3 = $i } }
    $t3Before = ($before.Nodes | Where-Object { $_.Name -eq 'top3' -and $_.Parent -eq 0 }).Size
    Check 'scan: a folder on another filesystem is listed but not walked' (
        ($fenced.Nodes[$t3].Flags -band 16) -and $fenced.Nodes[$t3].Size -eq 0 -and @($fenced.Nodes | Where-Object { $_.Parent -eq $t3 }).Count -eq 0)
    Check 'scan: and its contents are left out of the total' ($fenced.Nodes[0].Size -eq $before.Nodes[0].Size - $t3Before -and $t3Before -gt 0)

    # What the view does with a request: cache, reuse, rescan.
    $cache = New-SvPathMap
    $start = New-SvTree (Get-SvScan $sub $true 1 1 $null 3)
    $cache[$sub] = $start
    Check 'tree: going up from a folder leads to its parent' ($start.Up.Kind -eq 'scan' -and $start.Up.Path -eq $scanRoot)
    $calls = 0
    $never = { param($count) $script:calls++; $false }
    $up = Resolve-SvRequest @{ Kind = 'scan'; Path = $scanRoot } $start $cache 3 $never
    Check 'request: going up scans the parent and names the folder left' (
        $up.Tree.Root -eq $scanRoot -and $up.CameFrom -eq 'top2' -and $up.Tree.Nodes[0].Files -eq 100)
    Check 'request: the parent replaces the reused scan in the cache' ($cache.ContainsKey($scanRoot) -and -not $cache.ContainsKey($sub) -and $cache.Count -eq 1)
    Check 'request: files panel data survives the reuse' ($up.Tree.BigSize.Count -eq 2 -and $up.Tree.BigSize[0] -eq 1200000)
    $again = Resolve-SvRequest @{ Kind = 'scan'; Path = $scanRoot } $start $cache 3 $never
    Check 'request: a folder scanned before comes back at once' ([object]::ReferenceEquals($again.Tree, $up.Tree))
    [System.IO.File]::WriteAllBytes((Join-Path $scanRoot 'top3\after-cache.dat'), [byte[]]::new(10))
    $stale = Resolve-SvRequest @{ Kind = 'scan'; Path = $scanRoot } $start $cache 3 $never
    Check 'request: the cached tree does not see later changes' ($stale.Tree.Nodes[0].Files -eq 100)
    $stopped = Resolve-SvRequest @{ Kind = 'rescan'; Path = '' } $up.Tree $cache 3 { param($count) $true }
    Check 'request: a cancelled rescan keeps the tree and the cache' (
        [object]::ReferenceEquals($stopped.Tree, $up.Tree) -and $stopped.Message -eq 'Scan cancelled.' -and $cache.ContainsKey($scanRoot))
    $renewed = Resolve-SvRequest @{ Kind = 'rescan'; Path = '' } $up.Tree $cache 3 $never
    Check 'request: R rescans from the disk and sees the change' (
        -not [object]::ReferenceEquals($renewed.Tree, $up.Tree) -and $renewed.Tree.Nodes[0].Files -eq 101 -and $renewed.CameFrom -eq '')
    Check 'request: the rescan replaces the cached tree' ([object]::ReferenceEquals($cache[$scanRoot], $renewed.Tree))
    $gone = Resolve-SvRequest @{ Kind = 'scan'; Path = (Join-Path $scanRoot 'no-such-folder') } $renewed.Tree $cache 3 $never
    Check 'request: a missing folder keeps the view and says so' (
        [object]::ReferenceEquals($gone.Tree, $renewed.Tree) -and $gone.Message -like 'Folder not found:*' -and $cache.Count -eq 1)
    $drivesTree = (Resolve-SvRequest @{ Kind = 'drives'; Path = '' } $up.Tree $cache 3 $never).Tree
    Check 'request: the drive list is a tree of drives' ($drivesTree.Mode -eq 'drives' -and $drivesTree.Nodes.Count -ge 2 -and $null -eq $drivesTree.Up)
    $pick = (Get-ViewItems $drivesTree 0)[0]
    Check 'request: each drive shows free and total space' ($drivesTree.Notes[$pick.Index] -like '* free of *')
} finally {
    if (Test-Path -LiteralPath $scanRoot) { Remove-Item -LiteralPath $scanRoot -Recurse -Force }
}

# ---------------------------------------------------------------------------
# Report mode: both scripts agree, on a real folder tree
# ---------------------------------------------------------------------------
$fixture = Join-Path ([System.IO.Path]::GetFullPath([System.IO.Path]::GetTempPath())) "storage-view-test-$PID"
try {
    $bytes = { param($path, $count) [System.IO.File]::WriteAllBytes($path, [byte[]]::new($count)) }
    foreach ($d in 'big\deep', 'mid\a b', 'small', 'empty') { [void](New-Item -ItemType Directory -Force (Join-Path $fixture $d)) }
    & $bytes (Join-Path $fixture 'big\deep\blob.BIN') 3000000
    & $bytes (Join-Path $fixture 'big\one.txt') 1280
    & $bytes (Join-Path $fixture 'mid\a b\video.tar.gz') 900000
    & $bytes (Join-Path $fixture 'mid\notes.txt') 500000
    & $bytes (Join-Path $fixture 'small\.gitignore') 10
    & $bytes (Join-Path $fixture 'root file') 200000

    $ps = @(& pwsh -NoProfile -File (Join-Path $toolDir 'storage-view.ps1') $fixture -Depth 3 -MinPercent 0)
    Check 'report: PowerShell script exits 0' ($LASTEXITCODE -eq 0)
    Check 'report: total line' ($ps[1] -eq 'Total: 4.4 MB in 6 files') "$($ps[1])"
    Check 'report: largest file first' (($ps -join "`n") -match 'Largest files\n\s+[\d.]+%\s+2\.9 MB  big[\\/]deep[\\/]blob\.BIN')
    Check 'report: empty folder left out' (-not ($ps | Where-Object { $_ -match '\bempty$' }))

    # A folder reached by its Windows short name (PROGRA~1).
    # Not every drive makes short names, so this can be skipped.
    if ($IsWindows) {
        $short = (New-Object -ComObject Scripting.FileSystemObject).GetFolder($fixture).ShortPath
        if ($short -ne $fixture) {
            $viaShort = @(& pwsh -NoProfile -File (Join-Path $toolDir 'storage-view.ps1') $short -Depth 3 -MinPercent 0)
            Check 'report: a short path gives the same report' (($viaShort -join "`n") -eq ($ps -join "`n"))
        } else {
            Write-Output 'skip  report: this drive makes no short names'
        }
    }

    $said = (& pwsh -NoProfile -File (Join-Path $toolDir 'storage-view.ps1') $fixture -Threads 0 2>&1 | Out-String).Trim()
    Check 'report: -Threads 0 is an error' ($LASTEXITCODE -eq 1 -and $said -eq 'Error: -Threads must be between 1 and 64: 0') $said
    $t1 = @(& pwsh -NoProfile -File (Join-Path $toolDir 'storage-view.ps1') $fixture -Depth 3 -MinPercent 0 -Threads 1)
    $t8 = @(& pwsh -NoProfile -File (Join-Path $toolDir 'storage-view.ps1') $fixture -Depth 3 -MinPercent 0 -Threads 8)
    Check 'report: same output at 1, 3 and 8 threads' (($t1 -join "`n") -ceq ($ps -join "`n") -and ($t8 -join "`n") -ceq ($ps -join "`n"))
    $null = & pwsh -NoProfile -File (Join-Path $toolDir 'storage-view.ps1') (Join-Path $fixture 'nope') 2>&1
    Check 'report: missing folder exits 1' ($LASTEXITCODE -eq 1)
    $said = (& pwsh -NoProfile -File (Join-Path $toolDir 'storage-view.ps1') $fixture -Interactive 2>&1 | Out-String).Trim()
    Check 'interactive: refuses to run without a terminal' ($LASTEXITCODE -eq 1 -and $said -eq 'Error: -Interactive needs a terminal') $said
    $said = (& pwsh -NoProfile -File (Join-Path $toolDir 'storage-view.ps1') $fixture -NoMouse 2>&1 | Out-String).Trim()
    Check 'interactive: -NoMouse alone is an error' ($LASTEXITCODE -eq 1 -and $said -eq 'Error: -NoMouse only works with -Interactive') $said

    # Installed to another folder, without touching PATH.
    $into = Join-Path $fixture '..' "storage-view-install-$PID"
    $into = [System.IO.Path]::GetFullPath($into)
    try {
        $null = & pwsh -NoProfile -File (Join-Path $toolDir 'install.ps1') -Destination $into -NoPath
        Check 'install: exits 0' ($LASTEXITCODE -eq 0)
        # Run twice in one session, piped, as someone at a prompt would.
        $command = "`$a = @(& '$into/storage-view.ps1' '$fixture' -Depth 3 -MinPercent 0); " +
        "`$b = @(& '$into/storage-view.ps1' '$fixture' -Depth 3 -MinPercent 0); `$a; `$b"
        $twice = @(& pwsh -NoProfile -Command $command)
        Check 'install: the installed copy gives the same report, twice, down the pipeline' (
            ($twice -join "`n") -ceq (($ps + $ps) -join "`n")) "$($twice.Count) lines"
        Set-Content -LiteralPath (Join-Path $into 'mine.txt') -Value 'keep'
        $null = & pwsh -NoProfile -File (Join-Path $toolDir 'install.ps1') -Destination $into -NoPath -Uninstall
        Check 'uninstall: removes its own files and nothing else' (
            (@(Get-ChildItem -LiteralPath $into -Force).Name -join ',') -eq 'mine.txt')
    } finally {
        if (Test-Path -LiteralPath $into) { Remove-Item -LiteralPath $into -Recurse -Force }
    }

    # "bash" may be there and still not run this script: on
    # Windows it can be the WSL launcher, with no bash behind it.
    $haveBash = $false
    if (Get-Command bash -ErrorAction SilentlyContinue) {
        $null = & bash (Join-Path $toolDir 'storage-view.sh') --help 2>&1
        $haveBash = $LASTEXITCODE -eq 0
    }
    if ($haveBash) {
        $sh = @(& bash (Join-Path $toolDir 'storage-view.sh') $fixture --depth 3 --min-percent 0)
        # The scanned folder's own path differs in form, so
        # compare everything except the two lines that hold it.
        $strip = { param($lines) @($lines | Where-Object { $_ -notmatch 'storage-view-test-' } | ForEach-Object { $_.Replace('\', '/') }) }
        $a = & $strip $ps
        $b = & $strip $sh
        Check 'report: bash script prints the same report' (($a -join "`n") -eq ($b -join "`n")) "ps $($a.Count) lines, sh $($b.Count) lines"
    } else {
        Write-Output 'skip  report: no working bash, parity not checked'
    }
} finally {
    if (Test-Path -LiteralPath $fixture) { Remove-Item -LiteralPath $fixture -Recurse -Force }
}

Write-Output ''
Write-Output "$script:passed passed, $script:failed failed"
if ($script:failed -gt 0) { exit 1 }
exit 0
