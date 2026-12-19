#Requires -Version 7
# storage-view.ps1 -- Show which folders, files and file types
#                   use the most disk space under a folder.
# Usage: pwsh storage-view.ps1 [path] [-Depth n] [-Top n]
#        [-MinPercent n] [-Threads n]
#        [-Interactive [-NoMouse] [-NoAnimation]]
# Output: plain-text report to stdout, or with -Interactive
#         a full-screen view to move through with the keyboard
# Exit:   0 on success; 1 on argument or path error
# Spec:   storage-view.spec.md
# Parity: storage-view.sh

param(
    [Parameter(Position = 0)]
    [string]$Path = '.',
    [int]$Depth = 2,
    [int]$Top = 10,
    [double]$MinPercent = 1,
    [switch]$Interactive,
    [switch]$NoMouse,
    [switch]$NoAnimation,
    [int]$Threads = 0
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'storage-view-ui.ps1')
. (Join-Path $PSScriptRoot 'storage-view-scan.ps1')

function Stop-WithError([string]$Message) {
    [Console]::Error.WriteLine("Error: $Message")
    exit 1
}

# ---------------------------------------------------------------------------
# Argument checks (E1-E3)
# ---------------------------------------------------------------------------
if ($Depth -lt 1) { Stop-WithError "-Depth must be 1 or more: $Depth" }
if ($Top -lt 1) { Stop-WithError "-Top must be 1 or more: $Top" }
if ($MinPercent -lt 0 -or $MinPercent -gt 100) {
    Stop-WithError "-MinPercent must be between 0 and 100: $MinPercent"
}
if (-not (Test-Path -LiteralPath $Path -PathType Container)) {
    Stop-WithError "not a folder: $Path"
}
if ($PSBoundParameters.ContainsKey('Threads') -and ($Threads -lt 1 -or $Threads -gt 64)) {
    Stop-WithError "-Threads must be between 1 and 64: $Threads"
}
# Scanning is mostly waiting on the disk. Measured, 3 threads
# beat both 1 and 8.
if ($Threads -eq 0) { $Threads = [math]::Min(3, [Environment]::ProcessorCount) }
if ($NoAnimation -and -not $Interactive) { Stop-WithError '-NoAnimation only works with -Interactive' }
if ($NoMouse -and -not $Interactive) { Stop-WithError '-NoMouse only works with -Interactive' }
if ($Interactive) {
    # Checked before the scan, so a wrong setup fails at once.
    if ([Console]::IsInputRedirected -or [Console]::IsOutputRedirected) {
        Stop-WithError '-Interactive needs a terminal'
    }
    if (-not $Host.UI.SupportsVirtualTerminal) {
        Stop-WithError '-Interactive needs a terminal that supports colour escape codes'
    }
}

# GetFullPath also spells out Windows short names (PROGRA~1).
# The scan cuts this path off the front of the full paths it
# reads, so both have to be spelled the same way.
$root = [System.IO.Path]::GetFullPath((Resolve-Path -LiteralPath $Path).ProviderPath)

# ---------------------------------------------------------------------------
# Walk the tree (R1-R4)
# ---------------------------------------------------------------------------
# The interactive view scans for itself, further down, so it
# can show the scan as it runs.
if (-not $Interactive) {
    $scan = Get-SvScan $root $false $Depth $Top $null $Threads
    $nodes = $scan.Nodes
    $children = $scan.Children
    $skipped = $scan.Skipped
    $extSize = $scan.ExtSize
    $extFiles = $scan.ExtFiles
    $bigSize = $scan.BigSize
    $bigPath = $scan.BigPath
}


# ---------------------------------------------------------------------------
# Interactive view (R12-R18)
# ---------------------------------------------------------------------------
if ($Interactive) {
    . (Join-Path $PSScriptRoot 'storage-view-screen.ps1')
    $failure = Start-SvView $root $Threads ([bool]$NoMouse) ([bool]$NoAnimation)
    if ($failure) { Stop-WithError "interactive view stopped: $($failure.Exception.Message)" }
    exit 0
}
# ---------------------------------------------------------------------------
# Report (R5-R9)
# ---------------------------------------------------------------------------
$total = $nodes[0].Size
$out = [System.Collections.Generic.List[string]]::new()

function Get-Percent([long]$Size) {
    if ($total -le 0) { return [double]0 }
    return [double]$Size * 100 / $total
}

function Format-Lead([long]$Size) {
    $pct = (Format-Tenth (Get-Percent $Size)).PadLeft(5)
    return "$pct%  $((Format-Size $Size).PadLeft(9))"
}

function Add-FolderRow([long]$Size, [string]$Label, [int]$Level) {
    $fill = [int][math]::Floor((Get-Percent $Size) / 5 + 0.5)
    $bar = ('#' * $fill) + ('.' * (20 - $fill))
    $out.Add("$(Format-Lead $Size)  [$bar]  $('  ' * $Level)$Label")
}

$bySizeThenLabel = [System.Comparison[object]] {
    param($a, $b)
    if ($a.Size -ne $b.Size) { return $b.Size.CompareTo($a.Size) }
    return [string]::CompareOrdinal($a.Label, $b.Label)
}

function Add-Folder([int]$Index, [int]$Level) {
    $n = $nodes[$Index]
    Add-FolderRow $n.Size $n.Name $Level
    if ($n.Depth -ge $Depth) { return }

    $items = [System.Collections.Generic.List[object]]::new()
    if ($children.ContainsKey($Index)) {
        foreach ($c in $children[$Index]) {
            $items.Add([pscustomobject]@{
                    Label = $nodes[$c].Name; Size = $nodes[$c].Size; Index = $c
                })
        }
    }
    if ($n.OwnFiles -gt 0) {
        $items.Add([pscustomobject]@{
                Label = '(files here)'; Size = $n.OwnSize; Index = -1
            })
    }
    $items.Sort($bySizeThenLabel)

    $shown = 0
    foreach ($item in $items) {
        if ($shown -ge $Top) { break }
        if ((Get-Percent $item.Size) -lt $MinPercent) { break }
        $shown++
        if ($item.Index -ge 0) {
            Add-Folder $item.Index ($Level + 1)
        } else {
            Add-FolderRow $item.Size $item.Label ($Level + 1)
        }
    }

    $rest = $items.Count - $shown
    if ($rest -gt 0) {
        $restSize = [long]0
        for ($k = $shown; $k -lt $items.Count; $k++) {
            $restSize += $items[$k].Size
        }
        $word = if ($rest -eq 1) { 'item' } else { 'items' }
        Add-FolderRow $restSize "($rest smaller $word)" ($Level + 1)
    }
}

$out.Add("Storage view: $root")
$out.Add("Total: $(Format-Size $total) in $($nodes[0].Files) files")
$out.Add('')
$out.Add("Folders (depth $Depth, top $Top per folder, share of total)")
Add-Folder 0 0

$out.Add('')
$out.Add('Largest files')
$big = [System.Collections.Generic.List[object]]::new()
for ($k = 0; $k -lt $bigSize.Count; $k++) {
    $big.Add([pscustomobject]@{ Label = $bigPath[$k]; Size = $bigSize[$k] })
}
$big.Sort($bySizeThenLabel)
foreach ($f in $big) { $out.Add("$(Format-Lead $f.Size)  $($f.Label)") }

$out.Add('')
$out.Add('File types')
$types = [System.Collections.Generic.List[object]]::new()
foreach ($key in $extSize.Keys) {
    $types.Add([pscustomobject]@{ Label = $key; Size = $extSize[$key] })
}
$types.Sort($bySizeThenLabel)
for ($k = 0; $k -lt $types.Count -and $k -lt $Top; $k++) {
    $t = $types[$k]
    $count = $extFiles[$t.Label]
    $word = if ($count -eq 1) { 'file' } else { 'files' }
    $out.Add("$(Format-Lead $t.Size)  $($t.Label) ($count $word)")
}

if ($skipped -gt 0) {
    $out.Add('')
    $out.Add("Note: $skipped unreadable paths were skipped and are not counted.")
}

# A file name can hold control characters, which a terminal
# would obey. Show them as "?".
$out | ForEach-Object { [Console]::Out.WriteLine(($_ -replace '\p{Cc}', '?')) }
exit 0
