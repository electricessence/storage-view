# storage-view-ui.ps1 -- Pure helpers for storage-view.ps1.
# No console access and no file access: every function takes
# data and returns data, so tests can run them directly.
# Usage: dot-source it. . "$PSScriptRoot/storage-view-ui.ps1"
# Spec:  storage-view.spec.md
#
# A "tree" is a hashtable:
#   Nodes     list of folders, a parent always before its
#             children. Each has Name, Parent, Size, Files,
#             OwnSize, OwnFiles, Flags (2 hidden, 4 system,
#             8 link, 16 another filesystem) and, for a link,
#             Link (where it points). Index 0 is the scanned
#             folder.
#   Children  folder index -> list of child folder indexes
#   Sep       path separator
#   BigNode, BigName, BigSize
#             files of 1 MB or more, largest first
#   Enter, Leave
#             tree-order numbers from Set-UiTreeOrder
#   ItemCache empty hashtable, filled by Get-ViewItems. For a
#             tree still being scanned the caller empties it
#             before each frame, so between frames the rows
#             stay as drawn.
#   Open, Spin
#             for a tree still being scanned (Mode 'scanning'):
#             folder index -> folders still waiting under it,
#             and a counter that turns the spinner
#   Mode      'folders', or 'drives' for the list of drives
#   Up        where "up" leads from the top folder, or $null:
#             @{ Kind = 'scan' or 'drives'; Path; Label }
#   Notes     folder index -> extra text for the detail line

# ---------------------------------------------------------------------------
# Formatting
# ---------------------------------------------------------------------------

# One decimal place, rounded half up, built from integers so
# both scripts print the same digits.
function Format-Tenth([double]$Value) {
    $t = [long][math]::Floor($Value * 10 + 0.5)
    return '{0}.{1}' -f [long][math]::Floor($t / 10), ($t % 10)
}

function Format-Size([long]$Bytes) {
    if ($Bytes -lt 1024) { return "$Bytes B" }
    $v = [double]$Bytes
    $unit = 'B'
    foreach ($u in 'KB', 'MB', 'GB', 'TB', 'PB') {
        $v /= 1024
        $unit = $u
        if ($v -lt 1024) { break }
    }
    return "$(Format-Tenth $v) $unit"
}

function Format-UiPercent([double]$Part, [double]$Whole) {
    if ($Whole -le 0) { return '0.0' }
    return Format-Tenth ($Part * 100 / $Whole)
}

# Cut a string to a width, keeping its start or its end.
# Control characters become "?": a file name must not be able
# to send commands to the terminal or break the layout.
function Limit-UiText([string]$Text, [int]$Max, [switch]$KeepEnd) {
    if ($Max -le 0) { return '' }
    $Text = $Text -replace '[\x00-\x1f\x7f]', '?'
    if ($Text.Length -le $Max) { return $Text }
    if ($Max -le 2) { return $Text.Substring(0, $Max) }
    if ($KeepEnd) { return '..' + $Text.Substring($Text.Length - $Max + 2) }
    return $Text.Substring(0, $Max - 2) + '..'
}

# ---------------------------------------------------------------------------
# Treemap layout
# ---------------------------------------------------------------------------

# Squarified treemap in text cells. Returns one rect per value
# (X, Y, W, H in cells), or $null where the value gets no cell.
# The maths runs with heights multiplied by UiWide, then shared
# edges are rounded, so the rects tile the area with no gaps
# and no overlaps. A cell is about twice as tall as wide, so 2
# would aim for square blocks. 6 aims for blocks about three
# times wider than tall, which leaves room for names.
$script:UiWide = 6

function Get-TreemapLayout {
    param([double[]]$Values, [int]$Width, [int]$Height)

    $rects = [object[]]::new($Values.Count)
    $total = 0.0
    foreach ($v in $Values) { if ($v -gt 0) { $total += $v } }
    if ($total -le 0 -or $Width -lt 1 -or $Height -lt 1) { return , $rects }

    $tall = [double]$script:UiWide
    $scale = $Width * ($Height * $tall) / $total
    $rx = 0.0; $ry = 0.0; $rw = [double]$Width; $rh = $Height * $tall
    $raw = [object[]]::new($Values.Count)
    $rowArea = [System.Collections.Generic.List[double]]::new()
    $rowAt = [System.Collections.Generic.List[int]]::new()
    $rowSum = 0.0; $rowMax = 0.0; $rowMin = 0.0

    $worst = {
        param($sum, $max, $min, $side)
        $s2 = $sum * $sum
        $d2 = $side * $side
        [math]::Max($d2 * $max / $s2, $s2 / ($d2 * $min))
    }
    # Dot-sourced below, so it works on the variables above.
    $flush = {
        if ($rw -ge $rh) {
            $cw = $rowSum / $rh
            $y = $ry
            for ($k = 0; $k -lt $rowArea.Count; $k++) {
                $h = $rowArea[$k] / $cw
                $raw[$rowAt[$k]] = @($rx, $y, $cw, $h)
                $y += $h
            }
            $rx += $cw; $rw -= $cw
        } else {
            $ch = $rowSum / $rw
            $x = $rx
            for ($k = 0; $k -lt $rowArea.Count; $k++) {
                $w = $rowArea[$k] / $ch
                $raw[$rowAt[$k]] = @($x, $ry, $w, $ch)
                $x += $w
            }
            $ry += $ch; $rh -= $ch
        }
        $rowArea.Clear(); $rowAt.Clear()
        $rowSum = 0.0
    }

    for ($i = 0; $i -lt $Values.Count; $i++) {
        if ($Values[$i] -le 0) { continue }
        $a = $Values[$i] * $scale
        $side = [math]::Min($rw, $rh)
        if ($rowArea.Count -gt 0) {
            $now = & $worst $rowSum $rowMax $rowMin $side
            $next = & $worst ($rowSum + $a) ([math]::Max($rowMax, $a)) ([math]::Min($rowMin, $a)) $side
            if ($next -gt $now) { . $flush }
        }
        if ($rowArea.Count -eq 0) { $rowMax = $a; $rowMin = $a }
        else { $rowMax = [math]::Max($rowMax, $a); $rowMin = [math]::Min($rowMin, $a) }
        $rowArea.Add($a); $rowAt.Add($i)
        $rowSum += $a
    }
    if ($rowArea.Count -gt 0) { . $flush }

    $mode = [System.MidpointRounding]::AwayFromZero
    for ($i = 0; $i -lt $raw.Count; $i++) {
        $r = $raw[$i]
        if ($null -eq $r) { continue }
        $x0 = [math]::Min($Width, [int][math]::Round($r[0], $mode))
        $x1 = [math]::Min($Width, [int][math]::Round($r[0] + $r[2], $mode))
        $y0 = [math]::Min($Height, [int][math]::Round($r[1] / $tall, $mode))
        $y1 = [math]::Min($Height, [int][math]::Round(($r[1] + $r[3]) / $tall, $mode))
        if ($x1 - $x0 -lt 1 -or $y1 - $y0 -lt 1) { continue }
        $rects[$i] = [pscustomobject]@{ X = $x0; Y = $y0; W = $x1 - $x0; H = $y1 - $y0 }
    }
    return , $rects
}

# ---------------------------------------------------------------------------
# What a folder shows
# ---------------------------------------------------------------------------

$script:UiBySizeThenLabel = [System.Comparison[object]] {
    param($a, $b)
    if ($a.Size -ne $b.Size) { return $b.Size.CompareTo($a.Size) }
    return [string]::CompareOrdinal($a.Label, $b.Label)
}

# Rows for one folder: each sub-folder that holds files, plus
# one "(files here)" row, largest first, ties by name.
function Get-ViewItems {
    param($Tree, [int]$Index)

    if ($Tree.ItemCache.ContainsKey($Index)) { return , $Tree.ItemCache[$Index] }
    $items = [System.Collections.Generic.List[object]]::new()
    $live = $Tree.Mode -eq 'scanning'
    $glyph = ''
    if ($live) { $glyph = '|/-\'[$Tree.Spin % 4] }
    if ($Tree.Children.ContainsKey($Index)) {
        foreach ($c in $Tree.Children[$Index]) {
            $kid = $Tree.Nodes[$c]
            if ($kid.Flags -band 24) {
                # A link, or a folder on another filesystem:
                # listed so it can be seen and followed, but it
                # has no size here, as it is never walked.
                $note = '(another filesystem)'
                if ($kid.Flags -band 8) { $note = '-> ' + $kid.Link }
                $pad = ''
                if ($live) { $pad = '  ' }
                $items.Add([pscustomobject]@{
                        Label = "$pad$($kid.Name) $note"; Name = $kid.Name; Size = [long]0; Index = [int]$c
                        Kind = 'link'; Flags = [int]$kid.Flags
                    })
                continue
            }
            # While a scan runs, a folder with work still
            # waiting gets a spinner in front of its name, and
            # is listed even before any file is found in it.
            $lead = ''
            if ($live) {
                $lead = '  '
                if ([int]$Tree.Open[$c] -gt 0) { $lead = $glyph + ' ' }
                elseif ($kid.Files -le 0) { continue }
            } elseif ($kid.Files -le 0) { continue }
            $items.Add([pscustomobject]@{
                    Label = $lead + $kid.Name; Name = $kid.Name; Size = [long]$kid.Size; Index = [int]$c
                    Kind = 'folder'; Flags = [int]$kid.Flags
                })
        }
    }
    $node = $Tree.Nodes[$Index]
    if ($node.OwnFiles -gt 0) {
        $items.Add([pscustomobject]@{
                Label = '(files here)'; Name = '(files here)'; Size = [long]$node.OwnSize; Index = -1
                Kind = 'files'; Flags = 0
            })
    }
    $items.Sort($script:UiBySizeThenLabel)
    $Tree.ItemCache[$Index] = $items
    return , $items
}

# The blocks view folds every row under 2% of the folder into
# one block, when there are two or more of them. Returns the
# index of the first folded row, or the row count for no fold.
function Get-FoldStart {
    param($Items, [long]$Total)

    $count = $Items.Count
    if ($Total -le 0) { return $count }
    $k = 0
    while ($k -lt $count -and ($Items[$k].Size / $Total) -ge 0.02) { $k++ }
    if ($count - $k -ge 2) { return $k }
    return $count
}

# The blocks the map draws: the unfolded rows, then the fold.
function Get-BlockItems {
    param($Items, [int]$Fold)

    $blocks = [System.Collections.Generic.List[object]]::new()
    for ($i = 0; $i -lt $Fold; $i++) { $blocks.Add($Items[$i]) }
    if ($Fold -lt $Items.Count) {
        $rest = [long]0
        for ($i = $Fold; $i -lt $Items.Count; $i++) { $rest += $Items[$i].Size }
        $blocks.Add([pscustomobject]@{
                Label = "($($Items.Count - $Fold) smaller)"; Name = '(smaller)'; Size = $rest; Index = -1
                Kind = 'fold'; Flags = 0
            })
    }
    return , $blocks
}

# A folder can be opened when it has sub-folders to show. While
# a scan runs, also when it still has work waiting: it fills in
# once opened, and opening it moves the scan there.
function Test-UiCanOpen {
    param($Tree, [int]$Index)
    if ($Tree.Mode -eq 'scanning' -and [int]$Tree.Open[$Index] -gt 0) { return $true }
    foreach ($it in (Get-ViewItems $Tree $Index)) {
        if ($it.Kind -eq 'folder') { return $true }
    }
    return $false
}

# Remember which folder the highlight is on.
function Save-UiSelection {
    param($Tree, $State)
    $items = Get-ViewItems $Tree $State.Node
    $State.SelNode = -3
    if ($State.Sel -eq -1) { $State.SelNode = -2 }
    elseif ($State.Sel -ge 0 -and $State.Sel -lt $items.Count) {
        $it = $items[$State.Sel]
        if ($it.Kind -eq 'folder') { $State.SelNode = $it.Index }
        elseif ($it.Kind -eq 'files') { $State.SelNode = -1 }
    }
}

# Put the highlight back on the folder it was on, after the
# rows have been re-sorted. A row can also be gone: a folder
# that turned out to hold no files drops off the list when its
# scan ends. The highlight then stays at the same place in the
# list, moved up if the list got shorter.
function Restore-UiSelection {
    param($Tree, $State)

    $items = Get-ViewItems $Tree $State.Node
    $up = Get-UiUpRows $Tree $State
    if ($State.SelNode -eq -2 -and $up -gt 0) { $State.Sel = -1; return }
    if ($State.SelNode -ne -3) {
        for ($i = 0; $i -lt $items.Count; $i++) {
            $it = $items[$i]
            if (($State.SelNode -eq -1 -and $it.Kind -eq 'files') -or ($it.Kind -eq 'folder' -and $it.Index -eq $State.SelNode)) {
                $State.Sel = $i
                return
            }
        }
    }
    if ($State.Sel -ge $items.Count) { $State.Sel = $items.Count - 1 }
    if ($State.Sel -lt - $up) { $State.Sel = - $up }
    if ($items.Count -eq 0 -and $up -eq 0) { $State.Sel = 0 }
    Save-UiSelection $Tree $State
}

# Point the selection at the top folder's sub-folder called
# Name, if there is one, and scroll it into view.
function Select-UiFolder {
    param($Tree, $State, [string]$Name, [int]$Width, [int]$Height)

    if ($Name -eq '') { return }
    $items = Get-ViewItems $Tree $State.Node
    for ($i = 0; $i -lt $items.Count; $i++) {
        if ($items[$i].Kind -ne 'folder' -or $items[$i].Name -ne $Name) { continue }
        $State.Sel = $i
        $State.SelNode = $items[$i].Index
        $geo = Get-UiGeometry $Width $Height
        $row = $i + (Get-UiUpRows $Tree $State)
        if ($row -ge $State.Scroll + $geo.Rows) { $State.Scroll = $row - $geo.Rows + 1 }
        return
    }
}

# The folder with this full path, as an index, or -1 when the
# path is not part of this tree.
function Find-UiNodeByPath {
    param($Tree, [string]$Path)

    $how = [System.StringComparison]::OrdinalIgnoreCase
    if ($IsLinux) { $how = [System.StringComparison]::Ordinal }
    $sep = [string]$Tree.Sep
    $root = [string]$Tree.Nodes[0].Name
    $base = $root
    if (-not $base.EndsWith($sep)) { $base += $sep }
    if ($Path.Length -gt $root.Length -and $Path.EndsWith($sep)) { $Path = $Path.Substring(0, $Path.Length - 1) }
    if ($Path.Equals($root, $how) -or ($Path + $sep).Equals($base, $how)) { return 0 }
    if (-not $Path.StartsWith($base, $how)) { return -1 }
    $at = 0
    foreach ($part in $Path.Substring($base.Length).Split($sep)) {
        $found = -1
        if ($Tree.Children.ContainsKey($at)) {
            foreach ($c in $Tree.Children[$at]) {
                if ($Tree.Nodes[$c].Name.Equals($part, $how)) { $found = $c; break }
            }
        }
        if ($found -lt 0) { return -1 }
        $at = $found
    }
    return $at
}

function Get-UiFullPath {
    param($Tree, [int]$Index)

    $parts = [System.Collections.Generic.List[string]]::new()
    for ($i = $Index; $i -gt 0; $i = $Tree.Nodes[$i].Parent) { $parts.Insert(0, $Tree.Nodes[$i].Name) }
    $root = [string]$Tree.Nodes[0].Name
    if ($parts.Count -eq 0) { return $root }
    if (-not $root.EndsWith($Tree.Sep)) { $root += $Tree.Sep }
    return $root + ($parts -join $Tree.Sep)
}

# Number the folders in tree order, so "is this folder under
# that one" is two integer comparisons. Needs only Parent, and
# relies on a parent always sitting before its children.
function Set-UiTreeOrder {
    param($Tree)

    $n = $Tree.Nodes.Count
    $count = [int[]]::new($n)
    for ($i = $n - 1; $i -ge 0; $i--) {
        $count[$i]++
        if ($i -gt 0) { $count[$Tree.Nodes[$i].Parent] += $count[$i] }
    }
    $enter = [int[]]::new($n)
    $leave = [int[]]::new($n)
    $next = [int[]]::new($n)
    $next[0] = 1
    $leave[0] = $n - 1
    for ($i = 1; $i -lt $n; $i++) {
        $p = $Tree.Nodes[$i].Parent
        $enter[$i] = $next[$p]
        $next[$p] += $count[$i]
        $next[$i] = $enter[$i] + 1
        $leave[$i] = $enter[$i] + $count[$i] - 1
    }
    $Tree.Enter = $enter
    $Tree.Leave = $leave
}

# Largest files for the highlighted row: everything under a
# highlighted folder, or the files directly in the current
# folder for the "(files here)" row. With no row highlighted
# (or the "up" row), everything under the current folder.
# Paths are relative to the current folder.
function Get-UiPanelFiles {
    param($Tree, $State, [int]$Max)

    $result = @{ Title = 'Largest files'; Rows = [System.Collections.Generic.List[object]]::new() }
    if ($Max -lt 1) { return $result }
    $items = Get-ViewItems $Tree $State.Node
    $exact = -1
    if ($State.Lit -and $State.Sel -ge 0 -and $State.Sel -lt $items.Count) {
        $it = $items[$State.Sel]
        $result.Title = "Largest files in $($it.Name)"
        if ($it.Kind -eq 'link') {
            $result.Title = "$($it.Name) is a link. Open it to see its files."
            return $result
        }
        if ($it.Kind -eq 'folder') { $lo = $Tree.Enter[$it.Index]; $hi = $Tree.Leave[$it.Index] }
        else { $exact = $State.Node; $lo = 0; $hi = -1 }
    } else {
        $result.Title = "Largest files in $($Tree.Nodes[$State.Node].Name)"
        $lo = $Tree.Enter[$State.Node]; $hi = $Tree.Leave[$State.Node]
    }

    for ($k = 0; $k -lt $Tree.BigSize.Count -and $result.Rows.Count -lt $Max; $k++) {
        $at = $Tree.BigNode[$k]
        if ($exact -ge 0) { if ($at -ne $exact) { continue } }
        else {
            $e = $Tree.Enter[$at]
            if ($e -lt $lo -or $e -gt $hi) { continue }
        }
        $parts = [System.Collections.Generic.List[string]]::new()
        $parts.Add($Tree.BigName[$k])
        for ($i = $at; $i -ne $State.Node -and $i -gt 0; $i = $Tree.Nodes[$i].Parent) {
            $parts.Insert(0, $Tree.Nodes[$i].Name)
        }
        $result.Rows.Add([pscustomobject]@{ Path = ($parts -join $Tree.Sep); Size = [long]$Tree.BigSize[$k] })
    }
    return $result
}

# ---------------------------------------------------------------------------
# State and input
# ---------------------------------------------------------------------------

# Lit is the highlight. It stays off until an arrow key is
# pressed, so a mouse user never sees a selection.
function New-UiState {
    return @{
        Node = 0; Sel = 0; Scroll = 0; Lit = $false; Files = $false; Message = ''; Quit = $false
        # Which folder the highlight is on (-1: the files row,
        # -2: the up row, -3: not known). While a scan runs the
        # rows re-sort as sizes grow, so the highlight follows
        # the folder, not the row number.
        SelNode = -3
        # Set when the user asks for something outside the tree:
        # @{ Kind = 'scan'; Path }, @{ Kind = 'drives' } or
        # @{ Kind = 'rescan' } (scan the top folder again,
        # ignoring earlier results). The caller does it and
        # clears this.
        Request = $null
    }
}

# Screen regions for a window size. Rows count from 0:
# path line, rule, the map, rule, detail line, key line.
function Get-UiGeometry {
    param([int]$Width, [int]$Height)
    $mapW = [int][math]::Floor($Width * 0.56)
    return @{
        MapTop = 2
        MapH   = $Height - 5
        MapW   = $mapW
        PanelX = $mapW + 3
        PanelW = $Width - $mapW - 3
        Rows   = [math]::Max(1, $Height - 6)
    }
}

# Console key -> action name, or '' for a key that does nothing.
# The character is a fallback: with escape-sequence input on,
# some consoles report plain keys by character only.
function ConvertTo-UiKey {
    param([string]$KeyName, [bool]$Control, [char]$Char = [char]0)
    switch ($KeyName) {
        'UpArrow' { return 'Up' }
        'DownArrow' { return 'Down' }
        'Enter' { return 'Enter' }
        'Backspace' { return 'Back' }
        'Escape' { return 'Back' }
        'F' { return 'Files' }
        'R' { return 'Rescan' }
        'Q' { return 'Quit' }
        'C' { if ($Control) { return 'Quit' } }
    }
    switch ([int]$Char) {
        114 { return 'Rescan' }
        82 { return 'Rescan' }
        3 { return 'Quit' }
        13 { return 'Enter' }
        8 { return 'Back' }
        127 { return 'Back' }
        102 { return 'Files' }
        70 { return 'Files' }
        113 { return 'Quit' }
        81 { return 'Quit' }
    }
    return ''
}

# Terminal escape sequence (the part after ESC) -> action.
# Covers arrow keys, a left or back-button mouse press in SGR
# form, "[<0;col;rowM", and the window gaining or losing focus.
# Returns @{ Key; Col; Row }, Key '' if unknown.
function ConvertFrom-UiInput {
    param([string]$Sequence)

    $none = @{ Key = ''; Col = -1; Row = -1 }
    if ($Sequence -cmatch '^(\[|O)A$') { return @{ Key = 'Up'; Col = -1; Row = -1 } }
    if ($Sequence -cmatch '^(\[|O)B$') { return @{ Key = 'Down'; Col = -1; Row = -1 } }
    if ($Sequence -cmatch '^\[I$') { return @{ Key = 'FocusIn'; Col = -1; Row = -1 } }
    if ($Sequence -cmatch '^\[O$') { return @{ Key = 'FocusOut'; Col = -1; Row = -1 } }
    if ($Sequence -cmatch '^\[<(\d+);(\d+);(\d+)M$') {
        # Button 0 is the left button and 128 the back button,
        # which only some terminals send. Anything else (wheel,
        # right button, drag) is ignored.
        if ([int]$Matches[1] -eq 128) { return @{ Key = 'Back'; Col = -1; Row = -1 } }
        if ([int]$Matches[1] -ne 0) { return $none }
        return @{ Key = 'Click'; Col = [int]$Matches[2] - 1; Row = [int]$Matches[3] - 1 }
    }
    return $none
}

function Get-UiBlockRects {
    param($Tree, $State, $Geo)
    $items = Get-ViewItems $Tree $State.Node
    $fold = Get-FoldStart $items $Tree.Nodes[$State.Node].Size
    $blocks = Get-BlockItems $items $fold
    $rects = Get-TreemapLayout ([double[]]@($blocks | ForEach-Object { $_.Size })) $Geo.MapW $Geo.MapH
    return @{ Items = $items; Fold = $fold; Blocks = $blocks; Rects = $rects }
}

# The right-hand end of the top line: how big the folder in
# view is, or how the scan is going.
function Get-UiTopRight {
    param($Tree, $State)
    $node = $Tree.Nodes[$State.Node]
    if ($Tree.Mode -eq 'scanning') {
        return "scanning, $($Tree.Nodes.Count) folders   $(Format-Size $node.Size) so far"
    }
    return "$(Format-Size $node.Size)  $(Format-UiPercent $node.Size $Tree.Nodes[0].Size)% of total"
}

# The path on the top line, from the scanned folder down to
# the one in view: the text as drawn (its start cut off when
# it is too long) and, for each folder named in it, where its
# name sits, so a click on a name can go to that folder.
function Get-UiCrumbs {
    param($Tree, $State, [int]$Width)

    $chain = [System.Collections.Generic.List[int]]::new()
    for ($i = $State.Node; $i -gt 0; $i = $Tree.Nodes[$i].Parent) { $chain.Insert(0, $i) }
    $chain.Insert(0, 0)
    $full = ''
    $starts = [System.Collections.Generic.List[int]]::new()
    foreach ($i in $chain) {
        if ($full -ne '') { $full += ' > ' }
        $starts.Add($full.Length)
        $full += [string]$Tree.Nodes[$i].Name
    }
    $room = $Width - (Get-UiTopRight $Tree $State).Length - 16
    $shown = Limit-UiText $full $room -KeepEnd
    # With next to no room the text is not a clean tail of the
    # path, so no name in it can be told apart: nothing to click.
    if ($room -lt 3 -and $shown.Length -lt $full.Length) { return @{ Text = $shown; Parts = @() } }
    $cut = $full.Length - $shown.Length
    $floor = 0
    if ($cut -gt 0) { $floor = 2 }
    $parts = [System.Collections.Generic.List[object]]::new()
    for ($k = 0; $k -lt $chain.Count; $k++) {
        $from = [math]::Max($floor, $starts[$k] - $cut)
        $to = $starts[$k] - $cut + ([string]$Tree.Nodes[$chain[$k]].Name).Length
        if ($to -le $from -or $shown -eq '') { continue }
        # The text starts at column 14, after "storage-view  ".
        $parts.Add([pscustomobject]@{ Node = $chain[$k]; X = 14 + $from; Length = $to - $from })
    }
    return @{ Text = $shown; Parts = $parts }
}

# Go straight to a folder above the one in view, pointing at
# the folder on the way back down.
function Step-UiJump {
    param($Tree, $State, [int]$To)

    if ($To -lt 0 -or $To -ge $Tree.Nodes.Count -or $To -eq $State.Node) { return }
    $child = $State.Node
    while ($child -gt 0 -and $Tree.Nodes[$child].Parent -ne $To) { $child = $Tree.Nodes[$child].Parent }
    $State.Node = $To
    $State.Sel = 0
    $State.Scroll = 0
    $rows = Get-ViewItems $Tree $To
    for ($i = 0; $i -lt $rows.Count; $i++) {
        if ($rows[$i].Kind -eq 'folder' -and $rows[$i].Index -eq $child) { $State.Sel = $i; break }
    }
}

# What is at a screen cell: a row index, or a code. -1 nothing,
# -2 the grey "(N smaller)" block, -3 go up, -4 files panel,
# -5 quit, -6 rescan, -100 and below: the folder named at that
# place in the top line (folder index = -100 - code).
function Get-UiHit {
    param($Tree, $State, [int]$Width, [int]$Height, [int]$Col, [int]$Row)

    if ($Width -lt $script:UiMinWidth -or $Height -lt $script:UiMinHeight) { return -1 }
    $geo = Get-UiGeometry $Width $Height
    if ($Row -eq 0) {
        foreach ($part in (Get-UiCrumbs $Tree $State $Width).Parts) {
            if ($Col -ge $part.X -and $Col -lt $part.X + $part.Length) { return -100 - $part.Node }
        }
        return -1
    }
    $map = Get-UiBlockRects $Tree $State $geo
    $y = $Row - $geo.MapTop
    for ($b = 0; $b -lt $map.Rects.Count; $b++) {
        $r = $map.Rects[$b]
        if ($null -eq $r) { continue }
        if ($Col -ge $r.X -and $Col -lt $r.X + $r.W -and $y -ge $r.Y -and $y -lt $r.Y + $r.H) {
            if ($map.Blocks[$b].Kind -eq 'fold') { return -2 }
            return $b
        }
    }
    if (-not $State.Files -and $Col -ge $geo.PanelX -and $y -ge 1 -and $y -le $geo.Rows) {
        $i = $State.Scroll + $y - 1 - (Get-UiUpRows $Tree $State)
        if ($i -eq -1) { return -3 }
        if ($i -lt $map.Items.Count) { return $i }
    }
    if ($Row -eq $Height - 1) {
        foreach ($h in (Get-UiHints $State $Width)) {
            if ($Col -ge $h.X -and $Col -lt $h.X + $h.Length) { return $h.Code }
        }
    }
    return -1
}

# The list starts with one extra row that goes up a level:
# always inside a sub-folder, and at the top folder when the
# tree says where "up" leads (Tree.Up). It is row -1, ahead
# of the folder rows.
function Get-UiUpRows {
    param($Tree, $State)
    if ($State.Node -ne 0 -or $Tree.Up) { return 1 }
    return 0
}

function Get-UiUpLabel {
    param($Tree, $State)
    if ($State.Node -ne 0) { return [string]$Tree.Nodes[$Tree.Nodes[$State.Node].Parent].Name }
    if ($Tree.Up) { return [string]$Tree.Up.Label }
    return ''
}

# The key line: what each key does, where it sits, and the
# Get-UiHit code a click on it gives (-1 for no action).
function Get-UiHints {
    param($State, [int]$Width)

    $all = @(
        @('Up/Down', 'move', -1), @('Enter', 'open', -1), @('Backspace', 'up', -3),
        @('F', $(if ($State.Files) { 'folder list' } else { 'largest files' }), -4), @('Q', 'quit', -5),
        @('R', 'rescan', -6)
    )
    $hints = [System.Collections.Generic.List[object]]::new()
    $x = 0
    foreach ($h in $all) {
        $length = $h[0].Length + 1 + $h[1].Length
        if ($x + $length -gt $Width - 1) { break }
        $hints.Add([pscustomobject]@{ Key = $h[0]; Text = $h[1]; Code = $h[2]; X = $x; Length = $length })
        $x += $length + 3
    }
    return , $hints
}

function Open-UiItem {
    param($Tree, $State, $Items, [int]$Index)

    if ($Index -lt 0 -or $Index -ge $Items.Count) { return }
    $it = $Items[$Index]
    if ($Tree.Mode -eq 'drives') {
        # A drive has not been scanned yet: ask for that.
        $State.Request = @{ Kind = 'scan'; Path = $it.Name }
        return
    }
    if ($it.Kind -eq 'link') {
        # Follow it on request: jump when what it points to is
        # in this scan, else ask for a scan of the target. A
        # folder on another filesystem is scanned as itself.
        $node = $Tree.Nodes[$it.Index]
        $target = Get-UiFullPath $Tree $it.Index
        if ($node.Flags -band 8) {
            if ([string]$node.Link -eq '') { $State.Message = "Cannot read where $($it.Name) points."; return }
            try {
                $target = [System.IO.Path]::GetFullPath($node.Link, (Get-UiFullPath $Tree $node.Parent))
            } catch {
                $State.Message = "Cannot work out where $($it.Name) points: $($node.Link)"
                return
            }
            # "/data/" and "/data" are one folder: without the
            # trailing separator it matches what is cached.
            $root = [System.IO.Path]::GetPathRoot($target)
            if ($target.Length -gt $root.Length) { $target = $target.TrimEnd([System.IO.Path]::DirectorySeparatorChar) }
            $at = Find-UiNodeByPath $Tree $target
            if ($at -ge 0) {
                $State.Sel = 0
                $State.Scroll = 0
                if ($at -eq 0 -or (Test-UiCanOpen $Tree $at)) {
                    $State.Node = $at
                } else {
                    # Nothing to open inside: show it in its
                    # own folder, highlighted.
                    $State.Node = $Tree.Nodes[$at].Parent
                    $rows = Get-ViewItems $Tree $State.Node
                    for ($k = 0; $k -lt $rows.Count; $k++) { if ($rows[$k].Index -eq $at) { $State.Sel = $k } }
                    $State.Lit = $true
                }
                $State.Message = "Followed the link to $target"
                return
            }
        }
        $State.Request = @{ Kind = 'scan'; Path = $target }
        return
    }
    if ($it.Kind -eq 'folder' -and (Test-UiCanOpen $Tree $it.Index)) {
        $State.Node = $it.Index
        $State.Sel = 0
        $State.Scroll = 0
    } elseif ($it.Kind -eq 'folder') {
        $State.Message = "No folders inside $($it.Name). Press F to list its largest files."
    } else {
        $State.Message = 'That is a group of files, not a folder. Press F to list them.'
    }
}

function Step-UiBack {
    param($Tree, $State)

    if ($State.Node -eq 0) {
        # Above the scanned folder: the caller rescans.
        if ($Tree.Up) { $State.Request = $Tree.Up }
        elseif ($Tree.Mode -eq 'scanning') { $State.Request = @{ Kind = 'cancel'; Path = '' } }
        else { $State.Message = 'Already at the top.' }
        return
    }
    $from = $State.Node
    $State.Node = $Tree.Nodes[$from].Parent
    $State.Sel = 0
    $State.Scroll = 0
    $up = Get-ViewItems $Tree $State.Node
    for ($i = 0; $i -lt $up.Count; $i++) {
        if ($up[$i].Index -eq $from) { $State.Sel = $i; break }
    }
}

# Apply one action to the state, in place. Target is the
# Get-UiHit result for a Click.
function Step-State {
    param($Tree, $State, [string]$Key, [int]$Width, [int]$Height, [int]$Target = -1)

    $State.Message = ''
    $items = Get-ViewItems $Tree $State.Node
    $geo = Get-UiGeometry $Width $Height
    $follow = $State.Lit

    switch ($Key) {
        'Quit' { $State.Quit = $true }
        'Files' {
            if ($Tree.Mode -eq 'scanning') { $State.Message = 'The largest-files list is ready when the scan finishes.'; break }
            $State.Files = -not $State.Files
        }
        'Rescan' {
            if ($Tree.Mode -eq 'scanning') { $State.Message = 'Already scanning. Escape at the top folder cancels.'; break }
            $State.Request = @{ Kind = 'rescan'; Path = '' }
        }
        'Back' { Step-UiBack $Tree $State; $follow = $true }
        'Enter' {
            if (-not $State.Lit) { $State.Message = 'Press Up or Down to pick a folder, then Enter.'; break }
            if ($State.Sel -eq -1) { Step-UiBack $Tree $State; break }
            Open-UiItem $Tree $State $items $State.Sel
        }
        'Click' {
            # A click acts at once and never moves the highlight.
            $follow = $false
            if ($Target -le -100) {
                # A folder's name in the top line.
                Step-UiJump $Tree $State (-100 - $Target)
                $follow = $true
                break
            }
            switch ($Target) {
                -6 {
                    if ($Tree.Mode -eq 'scanning') { $State.Message = 'Already scanning. Escape at the top folder cancels.' }
                    else { $State.Request = @{ Kind = 'rescan'; Path = '' } }
                }
                -5 { $State.Quit = $true }
                -4 {
                    if ($Tree.Mode -eq 'scanning') { $State.Message = 'The largest-files list is ready when the scan finishes.' }
                    else { $State.Files = -not $State.Files }
                }
                -3 { Step-UiBack $Tree $State; $follow = $true }
                -2 {
                    $fold = Get-FoldStart $items $Tree.Nodes[$State.Node].Size
                    $rows = $items.Count + (Get-UiUpRows $Tree $State)
                    $State.Scroll = [math]::Max(0, [math]::Min($fold + (Get-UiUpRows $Tree $State), $rows - $geo.Rows))
                    $State.Message = 'The smaller ones are in the list on the right.'
                }
                default {
                    $before = $State.Node
                    Open-UiItem $Tree $State $items $Target
                    if ($State.Node -ne $before) { $follow = $true }
                }
            }
        }
        { $_ -in 'Up', 'Down' } {
            # The first press only turns the highlight on.
            if (-not $State.Lit) { $State.Lit = $true; $follow = $true; break }
            if ($Key -eq 'Up' -and $State.Sel -gt - (Get-UiUpRows $Tree $State)) { $State.Sel-- }
            if ($Key -eq 'Down' -and $State.Sel -lt $items.Count - 1) { $State.Sel++ }
        }
    }

    # Keep the selection valid, and its row inside the list.
    $up = Get-UiUpRows $Tree $State
    $count = (Get-ViewItems $Tree $State.Node).Count
    if ($State.Sel -ge $count) { $State.Sel = $count - 1 }
    if ($State.Sel -lt - $up) { $State.Sel = - $up }
    if ($count -eq 0 -and $up -eq 0) { $State.Sel = 0 }
    if ($follow) {
        $row = $State.Sel + $up
        if ($row -lt $State.Scroll) { $State.Scroll = $row }
        if ($row -ge $State.Scroll + $geo.Rows) { $State.Scroll = $row - $geo.Rows + 1 }
        if ($State.Scroll -lt 0) { $State.Scroll = 0 }
    }
}

# ---------------------------------------------------------------------------
# Drawing
# ---------------------------------------------------------------------------

# Turn a frame drawn as "move the cursor, write a piece" into
# one that rewrites every row left to right and erases what is
# left of it. No cell is ever blanked and then redrawn, so the
# screen does not flicker however often it is drawn.
function ConvertTo-UiRows {
    param([string]$Frame, [int]$Width, [int]$Height)

    $esc = [char]27
    $rows = [object[]]::new($Height)
    $moves = [regex]::Matches($Frame, "$esc\[(\d+);(\d+)H")
    for ($k = 0; $k -lt $moves.Count; $k++) {
        $move = $moves[$k]
        $from = $move.Index + $move.Length
        $to = $Frame.Length
        if ($k + 1 -lt $moves.Count) { $to = $moves[$k + 1].Index }
        $row = [int]$move.Groups[1].Value - 1
        if ($row -lt 0 -or $row -ge $Height -or $to -le $from) { continue }
        if ($null -eq $rows[$row]) { $rows[$row] = [System.Collections.ArrayList]::new() }
        $col = [int]$move.Groups[2].Value - 1
        [void]$rows[$row].Add(@{ Col = $col; Text = $Frame.Substring($from, $to - $from) })
    }

    $sb = [System.Text.StringBuilder]::new()
    for ($r = 0; $r -lt $Height; $r++) {
        [void]$sb.Append("$esc[$($r + 1);1H$esc[0m")
        $at = 0
        if ($null -ne $rows[$r]) {
            foreach ($piece in @($rows[$r] | Sort-Object -Stable { $_.Col })) {
                $col = $piece.Col
                if ($col -gt $at) { [void]$sb.Append(' ' * ($col - $at)) }
                elseif ($col -lt $at) { [void]$sb.Append("$esc[$($r + 1);$($col + 1)H") }
                [void]$sb.Append($piece.Text)
                $shown = ($piece.Text -replace "$esc\[[0-9;]*m", '').Length
                $at = [math]::Max($at, $col + $shown)
            }
        }
        [void]$sb.Append("$esc[0m")
        if ($at -lt $Width) { [void]$sb.Append("$esc[K") }
    }
    return $sb.ToString()
}

# Colours every 256-colour terminal has.
$script:UiHues = 67, 107, 173, 139, 73, 179, 167, 103
$script:UiFoldHue = 243
$script:UiMinWidth = 60
$script:UiMinHeight = 15

# The zoom animation: where a folder's block sits in the map
# (cells, relative to the map) and its colour (Hue), or $null
# when it has no block of its own in this view.
function Get-UiZoomRect {
    param($Tree, $State, [int]$Width, [int]$Height, [int]$NodeIndex)

    if ($Width -lt $script:UiMinWidth -or $Height -lt $script:UiMinHeight) { return $null }
    $map = Get-UiBlockRects $Tree $State (Get-UiGeometry $Width $Height)
    for ($b = 0; $b -lt $map.Blocks.Count; $b++) {
        if ($map.Blocks[$b].Kind -ne 'folder' -or $map.Blocks[$b].Index -ne $NodeIndex) { continue }
        $r = $map.Rects[$b]
        if ($null -eq $r) { return $null }
        return [pscustomobject]@{ X = $r.X; Y = $r.Y; W = $r.W; H = $r.H; Hue = $script:UiHues[$b % $script:UiHues.Count] }
    }
    return $null
}

# The rectangles in between From and To, Steps of them, ending
# on To. It moves fast first and settles, which reads as a
# zoom. Each is at least one cell.
function Get-UiZoomSteps {
    param($From, $To, [int]$Steps)

    $list = [System.Collections.Generic.List[object]]::new()
    for ($k = 1; $k -le $Steps; $k++) {
        $t = $k / [double]$Steps
        $t = 1 - (1 - $t) * (1 - $t)
        $mix = { param($a, $b) [int][math]::Round($a + ($b - $a) * $t, [System.MidpointRounding]::AwayFromZero) }
        # Move the four edges, not the size: an edge between
        # two positions inside the map stays inside the map.
        $x = & $mix $From.X $To.X
        $y = & $mix $From.Y $To.Y
        $right = & $mix ($From.X + $From.W) ($To.X + $To.W)
        $bottom = & $mix ($From.Y + $From.H) ($To.Y + $To.H)
        $list.Add([pscustomobject]@{ X = $x; Y = $y; W = [math]::Max(1, $right - $x); H = [math]::Max(1, $bottom - $y) })
    }
    return , $list
}

# The whole screen as one string of text and escape codes.
# Zoom, for one frame of the zoom animation: every block is
# drawn grey, and a rectangle (Zoom.Rect, with Zoom.Label and
# Zoom.Text inside) is drawn over them in Zoom.Hue, the colour
# of the folder being zoomed.
function Get-Frame {
    param($Tree, $State, [int]$Width, [int]$Height, $Zoom = $null)

    $csi = "$([char]27)["
    $reset = $csi + '0m'
    $dim = $csi + '38;5;245m'
    $key = $csi + '38;5;179m'
    $picked = $csi + '1m' + $csi + '48;5;255m' + $csi + '38;5;16m'
    $sb = [System.Text.StringBuilder]::new()
    $at = { param($row, $col) $csi + ($row + 1) + ';' + ($col + 1) + 'H' }
    [void]$sb.Append($reset + $csi + '2J')

    if ($Width -lt $script:UiMinWidth -or $Height -lt $script:UiMinHeight) {
        $text = "Window too small. Make it at least $($script:UiMinWidth) x $($script:UiMinHeight)."
        [void]$sb.Append((& $at 0 0) + (Limit-UiText $text ($Width - 1)))
        return ConvertTo-UiRows $sb.ToString() $Width $Height
    }

    $geo = Get-UiGeometry $Width $Height
    $node = $Tree.Nodes[$State.Node]
    $map = Get-UiBlockRects $Tree $State $geo
    $items = $map.Items
    $fold = $map.Fold
    $rule = '-' * $Width
    $hueOf = {
        param($i)
        if ($i -ge $fold) { $script:UiFoldHue } else { $script:UiHues[$i % $script:UiHues.Count] }
    }

    # Path line: where you are, and how big it is.
    $right = Get-UiTopRight $Tree $State
    $crumb = (Get-UiCrumbs $Tree $State $Width).Text
    [void]$sb.Append((& $at 0 0) + $key + 'storage-view' + $reset + '  ' + $crumb)
    [void]$sb.Append((& $at 0 ($Width - $right.Length)) + $right)
    [void]$sb.Append((& $at 1 0) + $dim + $rule + $reset)

    # The map. The highlighted row's block lights up; a row
    # below the fold lights the grey block.
    $current = if ($State.Lit -and $State.Sel -ge 0 -and $items.Count -gt 0) { [math]::Min($State.Sel, $fold) } else { -1 }
    for ($b = 0; $b -lt $map.Blocks.Count; $b++) {
        $r = $map.Rects[$b]
        if ($null -eq $r) { continue }
        $block = $map.Blocks[$b]
        $paint = if ($b -eq $current) { $picked } else { $csi + '48;5;' + (& $hueOf $b) + 'm' + $csi + '38;5;16m' }
        if ($null -ne $Zoom) { $paint = $csi + '48;5;238m' + $csi + '38;5;248m' }
        # The last column stays unpainted, as a gutter
        # between this block and the one to its right.
        $w = if ($r.W -ge 3) { $r.W - 1 } else { $r.W }
        $size = "$(Format-Size $block.Size)  $(Format-UiPercent $block.Size $node.Size)%"
        if ($size.Length -gt $w - 2) { $size = Format-Size $block.Size }
        for ($line = 0; $line -lt $r.H; $line++) {
            $text = ''
            if ($line -eq 0 -and $w -ge 5) {
                $text = ' ' + (Limit-UiText $block.Label ($w - 2))
                # A one-row block carries its size on the same line.
                if ($r.H -eq 1 -and $text.Length + 2 + $size.Length -le $w - 1) { $text += '  ' + $size }
            }
            if ($line -eq 1 -and $w -ge 10) { $text = ' ' + $size }
            $cells = $text.PadRight($w)
            $y = $r.Y + $line
            if ($null -eq $Zoom -or $y -lt $Zoom.Rect.Y -or $y -ge $Zoom.Rect.Y + $Zoom.Rect.H) {
                [void]$sb.Append((& $at ($geo.MapTop + $y) $r.X) + $paint + $cells + $reset)
                continue
            }
            # The zoom rectangle covers part of this row: draw
            # only what shows to its left and to its right.
            $left = [math]::Min($w, [math]::Max(0, $Zoom.Rect.X - $r.X))
            $right = [math]::Max(0, $Zoom.Rect.X + $Zoom.Rect.W - $r.X)
            if ($left -gt 0) {
                [void]$sb.Append((& $at ($geo.MapTop + $y) $r.X) + $paint + $cells.Substring(0, $left) + $reset)
            }
            if ($right -lt $w -and $left -lt $w) {
                [void]$sb.Append((& $at ($geo.MapTop + $y) ($r.X + $right)) + $paint + $cells.Substring($right) + $reset)
            }
        }
    }
    if ($null -ne $Zoom) {
        $z = $Zoom.Rect
        $zw = [math]::Min($z.W, $geo.MapW - $z.X)
        for ($line = 0; $line -lt $z.H -and $z.Y + $line -lt $geo.MapH; $line++) {
            $text = ''
            if ($line -eq 0 -and $zw -ge 5) { $text = ' ' + (Limit-UiText ([string]$Zoom.Label) ($zw - 2)) }
            if ($line -eq 1 -and $zw -ge 10) { $text = ' ' + (Limit-UiText ([string]$Zoom.Text) ($zw - 2)) }
            [void]$sb.Append((& $at ($geo.MapTop + $z.Y + $line) $z.X) + $csi + '48;5;' + $Zoom.Hue + 'm' + $csi + '38;5;16m' +
                $text.PadRight($zw) + $reset)
        }
    }

    if (-not $State.Files) {
        # The list: every row, ranked, scrolling.
        $up = Get-UiUpRows $Tree $State
        $rows = $items.Count + $up
        $last = [math]::Min($rows, $State.Scroll + $geo.Rows)
        $title = 'Folders here, largest first'
        if ($rows -gt $geo.Rows) { $title += "  $($State.Scroll + 1)-$last of $rows" }
        [void]$sb.Append((& $at $geo.MapTop $geo.PanelX) + $dim + (Limit-UiText $title $geo.PanelW) + $reset)
        for ($d = $State.Scroll; $d -lt $last; $d++) {
            $i = $d - $up
            $paint = if ($State.Lit -and $i -eq $State.Sel) { $picked } else { '' }
            $place = & $at ($geo.MapTop + 1 + $d - $State.Scroll) $geo.PanelX
            if ($i -eq -1) {
                # The row that goes up a level.
                $row = Limit-UiText ".. up to $(Get-UiUpLabel $Tree $State)" ($geo.PanelW - 4)
                [void]$sb.Append($place + '   ' + $paint + $row.PadRight($geo.PanelW - 4) + $reset)
                continue
            }
            $it = $items[$i]
            $lead = "$(Format-UiPercent $it.Size $node.Size)%".PadLeft(6) + ' ' + (Format-Size $it.Size).PadLeft(9) + '  '
            # A link has no size of its own to show.
            if ($it.Kind -eq 'link') { $lead = ''.PadLeft(7) + 'link'.PadLeft(9) + '  ' }
            $name = Limit-UiText $it.Label ($geo.PanelW - 4 - $lead.Length)
            $rest = ' ' * [math]::Max(0, $geo.PanelW - 4 - $lead.Length - $name.Length)
            # An S in the colour swatch marks a system folder.
            # A link's name is yellow, a hidden folder's grey.
            $ink = ''
            if ($it.Flags -band 2) { $ink = $dim }
            if ($it.Kind -eq 'link') { $ink = $csi + '38;5;220m' }
            $mark = '  '
            if ($it.Flags -band 4) { $mark = 'S ' }
            $swatch = $csi + '48;5;' + (& $hueOf $i) + 'm' + $csi + '38;5;16m' + $mark + $reset + ' '
            if ($paint -eq '' -and $ink -ne '') {
                [void]$sb.Append($place + $swatch + $lead + $ink + $name + $reset + $rest)
            } else {
                [void]$sb.Append($place + $swatch + $paint + $lead + $name + $rest + $reset)
            }
        }
    } else {
        $files = Get-UiPanelFiles $Tree $State $geo.Rows
        [void]$sb.Append((& $at $geo.MapTop $geo.PanelX) + $dim + (Limit-UiText $files.Title ($geo.PanelW - 1)) + $reset)
        if ($files.Rows.Count -eq 0) {
            [void]$sb.Append((& $at ($geo.MapTop + 1) $geo.PanelX) + $dim + (Limit-UiText 'No files of 1 MB or more.' ($geo.PanelW - 1)) + $reset)
        }
        for ($i = 0; $i -lt $files.Rows.Count; $i++) {
            $row = (Format-Size $files.Rows[$i].Size).PadLeft(9) + '  ' +
                (Limit-UiText $files.Rows[$i].Path ($geo.PanelW - 12) -KeepEnd)
            [void]$sb.Append((& $at ($geo.MapTop + 1 + $i) $geo.PanelX) + $row)
        }
    }

    # Detail line, then the keys.
    [void]$sb.Append((& $at ($Height - 3) 0) + $dim + $rule + $reset)
    $detail = $State.Message
    if (-not $detail -and $State.Lit -and $State.Sel -eq -1) {
        $detail = if ($State.Node -ne 0) { "Up to $(Get-UiFullPath $Tree $node.Parent)   Enter goes up" }
        elseif ($Tree.Up.Kind -eq 'scan') { "Up to $($Tree.Up.Path)   Enter scans it, which can take a while" }
        else { "Up to $(Get-UiUpLabel $Tree $State)   Enter goes there" }
    }
    if (-not $detail -and $State.Lit -and $items.Count -gt 0) {
        $it = $items[$State.Sel]
        $where = if ($it.Kind -eq 'folder' -or $it.Kind -eq 'link') { Get-UiFullPath $Tree $it.Index }
        else { "$($it.Name) in $(Get-UiFullPath $Tree $State.Node)" }
        $detail = "$where   $(Format-Size $it.Size)   $(Format-UiPercent $it.Size $node.Size)% of this folder"
        if ($it.Flags -band 8) { $detail = "$where -> $($Tree.Nodes[$it.Index].Link)   link, not followed or counted   Enter goes to it" }
        elseif ($it.Flags -band 16) { $detail = "$where   another filesystem, not scanned   Enter scans it" }
        if ($it.Flags -band 2) { $detail += '   hidden' }
        if ($it.Flags -band 4) { $detail += '   system' }
        if ($Tree.Mode -eq 'drives') {
            $detail = "$($it.Name)   $(Format-Size $it.Size) used   $($Tree.Notes[$it.Index])   Enter scans it"
        } elseif ($it.Kind -eq 'folder' -and (Test-UiCanOpen $Tree $it.Index)) { $detail += '   Enter opens it' }
    }
    if (-not $detail) {
        $detail = if ($items.Count -eq 0 -and $Tree.Mode -eq 'scanning') { 'Nothing found here yet. Still scanning.' }
        elseif ($items.Count -eq 0) { 'No files here.' }
        elseif ($Tree.Mode -eq 'drives') { 'Up or Down picks a drive, Enter scans it' }
        else { "$(Get-UiFullPath $Tree $State.Node)   Up or Down picks a folder" }
    }
    [void]$sb.Append((& $at ($Height - 2) 0) + (Limit-UiText $detail ($Width - 1) -KeepEnd))

    foreach ($h in (Get-UiHints $State $Width)) {
        [void]$sb.Append((& $at ($Height - 1) $h.X) + $key + $h.Key + $reset + ' ' + $dim + $h.Text + $reset)
    }
    return ConvertTo-UiRows $sb.ToString() $Width $Height
}
