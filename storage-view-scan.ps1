# storage-view-scan.ps1 -- The folder scan for storage-view.ps1.
# Usage: dot-source it. . "$PSScriptRoot/storage-view-scan.ps1"
# Spec:  storage-view.spec.md
#
# Get-SvScan walks a folder tree on several threads and returns
# one result. It only reads the disk.

class SvNode {
    [string]$Name
    [int]$Parent
    [int]$Depth
    [long]$Size
    [long]$Files
    [long]$OwnSize
    [long]$OwnFiles
    # 2 = hidden, 4 = system (the file-attribute bits),
    # 8 = a link to another folder, 16 = another filesystem.
    # Folders with 8 or 16 are listed but never walked.
    [int]$Flags
    # Where a link points, as the file system gives it.
    [string]$Link
}

# A path -> value map that compares paths the way the file
# system does: case ignored on Windows and macOS.
function New-SvPathMap {
    $comparer = if ($IsLinux) { [System.StringComparer]::Ordinal } else { [System.StringComparer]::OrdinalIgnoreCase }
    return , [System.Collections.Generic.Dictionary[string, object]]::new($comparer)
}

# Walk one or more folder trees on the calling thread. This
# function is also loaded into the worker threads, so it must
# stand alone: no script variables, no other functions, no
# classes. Folders come back as columns (one list per field).
# The first Paths.Count entries are the start folders
# themselves, in order, with parent -1.
#
# SplitAt n: walk breadth first and stop once n folders are
#   waiting. Used for the top of the tree, to get a spread of
#   folders to share out.
# Budget n: stop after walking n folders. Without SplitAt the
#   walk goes depth first, so what is left waiting is few and
#   each is a whole sub-tree.
#   Whatever is still waiting comes back as Pending. With both
#   0 the walk covers everything.
# Skip: full paths not to walk; they come back as Grafts.
# Mounts: full paths where another filesystem starts; they are
#   listed but not walked.
# Shared: a synchronized hashtable. Shared.Stop ends the walk
#   early; Shared[Slot] gets the folder count so far.
function Invoke-SvWalk {
    param(
        [string[]]$Paths, [int]$PrefixLength, [bool]$KeepAll, [int]$Top,
        [int]$SplitAt, [int]$Budget, $Skip, $Shared, [string]$Slot, $Mounts
    )

    # Plain ArrayList and hashtable on purpose. From PowerShell,
    # method calls on the typed collections (List[int].Add,
    # Dictionary.ContainsKey) are several times slower and make
    # the worker threads wait on each other.
    $names = [System.Collections.ArrayList]::new()
    $parents = [System.Collections.ArrayList]::new()

    $ownSize = [System.Collections.ArrayList]::new()
    $ownFiles = [System.Collections.ArrayList]::new()
    $flags = [System.Collections.ArrayList]::new()
    # Folder index -> where it points, for links.
    $links = @{}


    # Folders still to walk: taken from the front when walking
    # breadth first, from the back otherwise.
    $todoAt = [System.Collections.ArrayList]::new()
    $todoPath = [System.Collections.ArrayList]::new()
    foreach ($start in $Paths) {
        [void]$todoAt.Add($names.Count); [void]$todoPath.Add($start)
        [void]$names.Add(''); [void]$parents.Add(-1); [void]$ownSize.Add(0); [void]$ownFiles.Add(0)
        [void]$flags.Add(0)
    }
    $head = 0
    $graftAt = [System.Collections.ArrayList]::new()
    $graftPath = [System.Collections.ArrayList]::new()

    $ordinal = [System.StringComparer]::Ordinal
    $extSize = [hashtable]::new($ordinal)
    $extFiles = [hashtable]::new($ordinal)

    # Largest files seen so far, at most $Top of them. Ties on
    # size go to the path that sorts first, so the answer does
    # not depend on the order folders are walked in.
    $bigSize = [System.Collections.ArrayList]::new()
    $bigPath = [System.Collections.ArrayList]::new()
    $bigMin = [long]0
    $bigMinAt = 0

    # KeepAll only: every file of 1 MB or more.
    $allNode = [System.Collections.ArrayList]::new()
    $allName = [System.Collections.ArrayList]::new()
    $allSize = [System.Collections.ArrayList]::new()

    # Hidden and system entries count too, so skip nothing by
    # attribute. Unreadable folders throw, and get counted.
    $opts = [System.IO.EnumerationOptions]::new()
    $opts.AttributesToSkip = 0
    $opts.IgnoreInaccessible = $false

    $skipped = 0
    $stopped = $false
    $dirFlag = [int][System.IO.FileAttributes]::Directory
    $linkFlag = [int][System.IO.FileAttributes]::ReparsePoint

    $walked = 0
    while ($todoAt.Count -gt $head) {
        if ($Budget -gt 0 -and $walked -ge $Budget) { break }
        $walked++
        if ($SplitAt -gt 0) {
            if ($todoAt.Count - $head -ge $SplitAt) { break }
            $i = $todoAt[$head]; $dir = $todoPath[$head]
            $head++
        } else {
            $last = $todoAt.Count - 1
            $i = $todoAt[$last]; $dir = $todoPath[$last]
            $todoAt.RemoveAt($last); $todoPath.RemoveAt($last)
        }
        if ($null -ne $Shared) {
            if ($Shared.Stop) { $stopped = $true; break }
            $Shared[$Slot] = $names.Count
        }

        $sizeHere = [long]0
        $filesHere = [long]0
        try {
            $info = [System.IO.DirectoryInfo]::new($dir)
            foreach ($e in $info.EnumerateFileSystemInfos('*', $opts)) {
                $attr = [int]$e.Attributes
                if ($attr -band $dirFlag) {
                    [void]$names.Add($e.Name); [void]$parents.Add($i)
                    [void]$ownSize.Add(0); [void]$ownFiles.Add(0)
                    $full = $e.FullName
                    if ($attr -band $linkFlag) {
                        # Symlinks, junctions and mount points
                        # point elsewhere. Following them would
                        # count things twice, or loop for ever,
                        # so they are listed and not walked.
                        # Other marked folders (OneDrive's, for
                        # one) point nowhere and are ordinary
                        # folders to walk.
                        $target = ''
                        $isLink = $true
                        try {
                            $target = $e.LinkTarget
                            if ($null -eq $target) { $isLink = $false }
                        } catch { $target = '' }
                        if ($isLink) {
                            [void]$flags.Add(($attr -band 6) -bor 8)
                            $links[$names.Count - 1] = [string]$target
                            continue
                        }
                    }
                    if ($null -ne $Mounts -and $Mounts.Contains($full)) {
                        [void]$flags.Add(($attr -band 6) -bor 16)
                        continue
                    }
                    [void]$flags.Add($attr -band 6)
                    if ($null -ne $Skip -and $Skip.Contains($full)) {
                        [void]$graftAt.Add($names.Count - 1); [void]$graftPath.Add($full)
                    } else {
                        [void]$todoAt.Add($names.Count - 1); [void]$todoPath.Add($full)
                    }
                    continue
                }

                $len = [long]$e.Length
                $sizeHere += $len
                $filesHere++
                $name = $e.Name
                if ($KeepAll -and $len -ge 1MB) {
                    [void]$allNode.Add($i); [void]$allName.Add($name); [void]$allSize.Add($len)
                }

                # Plain assignments on purpose. "$ext = if ..."
                # starts a pipeline for every file, which is slow
                # and makes the worker threads wait on each other.
                $dot = $name.LastIndexOf('.')
                $ext = '(none)'
                if ($dot -gt 0 -and $dot -lt $name.Length - 1) { $ext = $name.Substring($dot).ToLowerInvariant() }
                if ($extSize.ContainsKey($ext)) {
                    $extSize[$ext] += $len
                    $extFiles[$ext]++
                } else {
                    $extSize[$ext] = $len
                    $extFiles[$ext] = 1
                }

                if ($bigSize.Count -lt $Top) {
                    [void]$bigSize.Add($len)
                    [void]$bigPath.Add($e.FullName.Substring($PrefixLength))
                } elseif ($len -lt $bigMin) {
                    continue
                } else {
                    $rel = $e.FullName.Substring($PrefixLength)
                    if ($len -eq $bigMin -and [string]::CompareOrdinal($rel, $bigPath[$bigMinAt]) -ge 0) { continue }
                    $bigSize[$bigMinAt] = $len
                    $bigPath[$bigMinAt] = $rel
                }
                if ($bigSize.Count -eq $Top) {
                    # The one to beat: smallest size, and among
                    # equals the path that sorts last.
                    $bigMinAt = 0
                    for ($k = 1; $k -lt $Top; $k++) {
                        if ($bigSize[$k] -lt $bigSize[$bigMinAt] -or ($bigSize[$k] -eq $bigSize[$bigMinAt] -and
                                [string]::CompareOrdinal($bigPath[$k], $bigPath[$bigMinAt]) -gt 0)) {
                            $bigMinAt = $k
                        }
                    }
                    $bigMin = $bigSize[$bigMinAt]
                }
            }
        } catch {
            $skipped++
        }
        $ownSize[$i] = $sizeHere
        $ownFiles[$i] = $filesHere
    }

    $pendingAt = [System.Collections.ArrayList]::new()
    $pendingPath = [System.Collections.ArrayList]::new()
    for ($k = $head; $k -lt $todoAt.Count; $k++) { [void]$pendingAt.Add($todoAt[$k]); [void]$pendingPath.Add($todoPath[$k]) }

    return @{
        Names = $names; Parents = $parents; OwnSize = $ownSize; OwnFiles = $ownFiles; Flags = $flags; Links = $links; Starts = $Paths.Count
        ExtSize = $extSize; ExtFiles = $extFiles; BigSize = $bigSize; BigPath = $bigPath
        AllNode = $allNode; AllName = $allName; AllSize = $allSize
        Skipped = $skipped; Stopped = $stopped
        PendingAt = $pendingAt; PendingPath = $pendingPath; GraftAt = $graftAt; GraftPath = $graftPath
    }
}

# Fold one walk's columns into the running result. Units says
# which folder (index in Acc.Nodes) each of the walk's start
# folders is. Totals are kept current as parts arrive: every
# folder's Size and Files always cover what has been found
# under it so far, so the tree can be shown while it grows.
function Add-SvPart {
    param($Acc, $Part, [int[]]$Units)

    # The walk's folder j, past the start folders, becomes
    # folder $off + j.
    $starts = $Part.Starts
    $nodes = $Acc.Nodes
    $off = $nodes.Count - $starts
    $count = $Part.Names.Count
    # The columns as plain variables: looking each one up in
    # the part for every folder is what made merging slow.
    $partNames = $Part.Names
    $partParents = $Part.Parents
    $partSize = $Part.OwnSize
    $partFiles = $Part.OwnFiles
    $partFlags = $Part.Flags
    $partLinks = $Part.Links
    $keepAll = $Acc.KeepAll
    $kidsOf = $Acc.Children

    # Totals inside this part: a folder's own files plus all
    # that this walk found below it. A parent always sits
    # before its children, so one backwards pass does it.
    $subSize = [long[]]::new($count)
    $subFiles = [long[]]::new($count)
    for ($j = 0; $j -lt $count; $j++) {
        $subSize[$j] = $partSize[$j]
        $subFiles[$j] = $partFiles[$j]
    }
    for ($j = $count - 1; $j -ge $starts; $j--) {
        $p = $partParents[$j]
        $subSize[$p] += $subSize[$j]
        $subFiles[$p] += $subFiles[$j]
    }

    # Each start folder has now been walked: add what was
    # found to it and to every folder above it, and count one
    # fewer folder waiting under each of them (Open).
    # A start folder the walk ran out of budget for comes back
    # among the pending ones, untouched: it just rejoins the
    # queue, with no bookkeeping either way.
    $untouched = [bool[]]::new($starts)
    foreach ($at in $Part.PendingAt) { if ($at -lt $starts) { $untouched[$at] = $true } }
    for ($j = 0; $j -lt $starts; $j++) {
        if ($untouched[$j]) { continue }
        $unit = $Units[$j]
        $nodes[$unit].OwnSize += $Part.OwnSize[$j]
        $nodes[$unit].OwnFiles += $Part.OwnFiles[$j]
        for ($a = $unit; $a -ge 0; $a = $nodes[$a].Parent) {
            $nodes[$a].Size += $subSize[$j]
            $nodes[$a].Files += $subFiles[$j]
            $Acc.Open[$a] -= 1
        }
    }
    for ($j = $starts; $j -lt $count; $j++) {
        $n = [SvNode]::new()
        $n.Name = $partNames[$j]
        $p = $partParents[$j]
        if ($p -lt $starts) { $p = $Units[$p] } else { $p += $off }
        $n.Parent = $p
        $n.Depth = $nodes[$p].Depth + 1
        $n.OwnSize = $partSize[$j]
        $n.OwnFiles = $partFiles[$j]
        $n.Size = $subSize[$j]
        $n.Files = $subFiles[$j]
        $n.Flags = $partFlags[$j]
        if ($n.Flags -band 8) { $n.Link = $partLinks[$j] }
        if ($keepAll) {
            $kids = $kidsOf[$p]
            if ($null -eq $kids) {
                $kids = [System.Collections.ArrayList]::new()
                $kidsOf[$p] = $kids
            }
            [void]$kids.Add($nodes.Count)
        }
        [void]$nodes.Add($n)
    }
    for ($k = 0; $k -lt $Part.AllSize.Count; $k++) {
        $at = $Part.AllNode[$k]
        if ($at -lt $starts) { $at = $Units[$at] } else { $at += $off }
        $Acc.AllNode.Add($at)
        $Acc.AllName.Add($Part.AllName[$k])
        $Acc.AllSize.Add($Part.AllSize[$k])
    }
    foreach ($key in $Part.ExtSize.Keys) {
        if ($Acc.ExtSize.ContainsKey($key)) {
            $Acc.ExtSize[$key] += $Part.ExtSize[$key]
            $Acc.ExtFiles[$key] += $Part.ExtFiles[$key]
        } else {
            $Acc.ExtSize[$key] = $Part.ExtSize[$key]
            $Acc.ExtFiles[$key] = $Part.ExtFiles[$key]
        }
    }
    for ($k = 0; $k -lt $Part.BigSize.Count; $k++) {
        $Acc.TopSize.Add($Part.BigSize[$k])
        $Acc.TopPath.Add($Part.BigPath[$k])
    }
    $Acc.Skipped += $Part.Skipped

    # Folders the walk did not reach go on a queue: the focus
    # queue when they are under the folder being looked at,
    # the main queue otherwise.
    for ($k = 0; $k -lt $Part.PendingAt.Count; $k++) {
        $at = $Part.PendingAt[$k]
        if ($at -lt $starts) {
            $at = $Units[$at]
        } else {
            $at += $off
            for ($a = $at; $a -ge 0; $a = $nodes[$a].Parent) { $Acc.Open[$a] += 1 }
        }
        if ($Acc.Focus -gt 0 -and (Test-SvUnder $Acc $at $Acc.Focus)) {
            [void]$Acc.FocusAt.Add($at); [void]$Acc.FocusPath.Add($Part.PendingPath[$k])
        } else {
            [void]$Acc.PendingAt.Add($at); [void]$Acc.PendingPath.Add($Part.PendingPath[$k])
        }
    }
    # Folders known from an earlier scan are copied in now.
    for ($k = 0; $k -lt $Part.GraftAt.Count; $k++) {
        $at = $Part.GraftAt[$k]
        if ($at -lt $starts) { $at = $Units[$at] } else { $at += $off }
        $path = $Part.GraftPath[$k]
        Add-SvGraft $Acc $Acc.Known[$path] $at $path.Substring($Acc.PrefixLength)
    }
}

# Is folder Node inside folder Above (or is it Above itself)?
function Test-SvUnder {
    param($Acc, [int]$Node, [int]$Above)

    $nodes = $Acc.Nodes
    $floor = $nodes[$Above].Depth
    for ($a = $Node; $a -ge 0 -and $nodes[$a].Depth -ge $floor; $a = $nodes[$a].Parent) {
        if ($a -eq $Above) { return $true }
    }
    return $false
}

# Copy an earlier scan in under folder Unit, instead of walking
# that folder again. Its totals are already final.
function Add-SvGraft {
    param($Acc, $Old, [int]$Unit, [string]$RelativePath)

    $nodes = $Acc.Nodes
    $off = $nodes.Count - 1
    $base = $nodes[$Unit]
    $base.OwnSize += $Old.Nodes[0].OwnSize
    $base.OwnFiles += $Old.Nodes[0].OwnFiles
    for ($a = $Unit; $a -ge 0; $a = $nodes[$a].Parent) {
        $nodes[$a].Size += $Old.Nodes[0].Size
        $nodes[$a].Files += $Old.Nodes[0].Files
    }
    for ($j = 1; $j -lt $Old.Nodes.Count; $j++) {
        $from = $Old.Nodes[$j]
        $n = [SvNode]::new()
        $n.Name = $from.Name
        $p = $Unit
        if ($from.Parent -ne 0) { $p = $off + $from.Parent }
        $n.Parent = $p
        $n.Depth = $base.Depth + $from.Depth
        $n.OwnSize = $from.OwnSize
        $n.OwnFiles = $from.OwnFiles
        $n.Size = $from.Size
        $n.Files = $from.Files
        $n.Flags = $from.Flags
        $n.Link = $from.Link
        if ($Acc.KeepAll) {
            $kids = $Acc.Children[$p]
            if ($null -eq $kids) {
                $kids = [System.Collections.ArrayList]::new()
                $Acc.Children[$p] = $kids
            }
            [void]$kids.Add($nodes.Count)
        }
        [void]$nodes.Add($n)
    }
    for ($k = 0; $k -lt $Old.AllSize.Count; $k++) {
        $at = $Old.AllNode[$k]
        if ($at -eq 0) { $at = $Unit } else { $at += $off }
        $Acc.AllNode.Add($at)
        $Acc.AllName.Add($Old.AllName[$k])
        $Acc.AllSize.Add($Old.AllSize[$k])
    }
    foreach ($key in $Old.ExtSize.Keys) {
        if ($Acc.ExtSize.ContainsKey($key)) {
            $Acc.ExtSize[$key] += $Old.ExtSize[$key]
            $Acc.ExtFiles[$key] += $Old.ExtFiles[$key]
        } else {
            $Acc.ExtSize[$key] = $Old.ExtSize[$key]
            $Acc.ExtFiles[$key] = $Old.ExtFiles[$key]
        }
    }
    for ($k = 0; $k -lt $Old.BigSize.Count; $k++) {
        $Acc.TopSize.Add($Old.BigSize[$k])
        $Acc.TopPath.Add($RelativePath + $Acc.Sep + $Old.BigPath[$k])
    }
    $Acc.Skipped += $Old.Skipped
}

# The places where another filesystem is attached, as a set of
# full paths, so a scan stays on the filesystem it started on:
# on Linux that keeps it out of /proc, /sys and other disks,
# on macOS out of /Volumes and /dev. Windows needs none: there
# such places are links, which are never walked anyway.
function Get-SvMounts {
    if ($IsWindows) { return $null }
    $comparer = [System.StringComparer]::Ordinal
    if ($IsMacOS) { $comparer = [System.StringComparer]::OrdinalIgnoreCase }
    $set = [System.Collections.Generic.HashSet[string]]::new($comparer)
    foreach ($drive in [System.IO.DriveInfo]::GetDrives()) {
        $name = $drive.Name
        if ($name.Length -gt 1) { [void]$set.Add($name.TrimEnd('/')) }
    }
    if ($set.Count -eq 0) { return $null }
    return , $set
}

# Start a scan and return it as a session: a hashtable that
# Step-SvScan moves forward a little at a time, so the caller
# can draw and take input in between.
#   KeepAll  keep what the interactive view needs: children at
#            every depth and every file of 1 MB or more.
#   Threads  worker threads. The top of the tree is walked here
#            until SplitAt folders are waiting (default four
#            per thread); the workers share those out.
#   Known    path map (New-SvPathMap) of earlier scan results.
#            A folder found in it is not walked; its earlier
#            result is copied in.
#   Budget   folders one worker call walks before handing the
#            rest back. Only tests change it.
#   Mounts   set of paths where another filesystem starts
#            (Get-SvMounts when not given). Only tests pass it.
# In the session: Nodes (the tree so far, totals current),
# Children (KeepAll only), Open (folder index -> folders still
# waiting under it), Done.
function New-SvScanSession {
    param(
        [string]$Root, [bool]$KeepAll, [int]$Depth, [int]$Top,
        [int]$Threads = 1, [int]$SplitAt = 0, $Known = $null, [int]$Budget = 2048, $Mounts = $null
    )

    # Spelled out in full: see the note in storage-view.ps1.
    $Root = [System.IO.Path]::GetFullPath($Root)
    if ($Threads -lt 1) { $Threads = 1 }
    if ($SplitAt -lt 1) { $SplitAt = 4 * $Threads }
    if ($null -eq $Mounts) { $Mounts = Get-SvMounts }
    $sep = [string][System.IO.Path]::DirectorySeparatorChar
    $prefix = $Root
    if (-not $prefix.EndsWith($sep)) { $prefix += $sep }

    $skip = $null
    if ($null -ne $Known -and $Known.Count -gt 0) {
        $skip = [System.Collections.Generic.HashSet[string]]::new([string[]]@($Known.Keys), $Known.Comparer)
    }

    $ordinal = [System.StringComparer]::Ordinal
    $acc = @{
        Root = $Root; Sep = $sep; PrefixLength = $prefix.Length; Skipped = 0
        KeepAll = $KeepAll; Depth = $Depth; Top = $Top; Threads = $Threads; Budget = $Budget
        Skip = $skip; Known = $Known; Mounts = $Mounts
        # A plain ArrayList: its Add is several times cheaper
        # from PowerShell than a typed list's.
        Nodes = [System.Collections.ArrayList]::new()
        Children = @{}
        Open = @{ 0 = 1 }
        ExtSize = [System.Collections.Generic.Dictionary[string, long]]::new($ordinal)
        ExtFiles = [System.Collections.Generic.Dictionary[string, long]]::new($ordinal)
        TopSize = [System.Collections.Generic.List[long]]::new()
        TopPath = [System.Collections.Generic.List[string]]::new()
        AllNode = [System.Collections.Generic.List[int]]::new()
        AllName = [System.Collections.Generic.List[string]]::new()
        AllSize = [System.Collections.Generic.List[long]]::new()
        # Two queues of folders waiting for a worker. Focus is
        # the folder being looked at (0: none); folders under
        # it wait on the focus queue and go first.
        PendingAt = [System.Collections.ArrayList]::new(); PendingPath = [System.Collections.ArrayList]::new(); Next = 0
        FocusAt = [System.Collections.ArrayList]::new(); FocusPath = [System.Collections.ArrayList]::new(); FocusNext = 0
        Focus = 0
        Running = [System.Collections.Generic.List[object]]::new()
        Pool = $null; Shared = $null; Worker = ''; Serial = 0
        Done = $false; Stopped = $false
    }

    # Top of the tree, on this thread.
    $first = [SvNode]::new()
    $first.Name = $Root
    $first.Parent = -1
    [void]$acc.Nodes.Add($first)
    Add-SvPart $acc (Invoke-SvWalk @($Root) $prefix.Length $KeepAll $Top $SplitAt 0 $skip $null '' $Mounts) @(0)

    if ($acc.PendingAt.Count -eq 0) {
        $acc.Done = $true
        return $acc
    }
    $acc.Shared = [hashtable]::Synchronized(@{ Stop = $false })
    $state = [System.Management.Automation.Runspaces.InitialSessionState]::CreateDefault2()
    $state.Commands.Add([System.Management.Automation.Runspaces.SessionStateFunctionEntry]::new(
            'Invoke-SvWalk', ${function:Invoke-SvWalk}.ToString()))
    $acc.Pool = [runspacefactory]::CreateRunspacePool(1, $Threads, $state, $Host)
    $acc.Pool.Open()
    $acc.Worker = {
        param($Paths, $PrefixLength, $KeepAll, $Top, $Budget, $Skip, $Shared, $Slot, $Mounts)
        Invoke-SvWalk -Paths $Paths -PrefixLength $PrefixLength -KeepAll $KeepAll -Top $Top `
            -SplitAt 0 -Budget $Budget -Skip $Skip -Shared $Shared -Slot $Slot -Mounts $Mounts
    }.ToString()
    return $acc
}

# The next batch of waiting folders for one worker call, or
# $null when nothing is waiting. The focus queue goes first.
# Folders go out in batches, so thousands of small ones do not
# mean thousands of tiny jobs.
function Get-SvBatch {
    param($Session)

    $at = [System.Collections.ArrayList]::new()
    $path = [System.Collections.ArrayList]::new()
    $waiting = $Session.FocusAt.Count - $Session.FocusNext
    if ($waiting -gt 0) {
        $size = [math]::Max(1, [math]::Min(256, [int][math]::Ceiling($waiting / (4.0 * $Session.Threads))))
        while ($at.Count -lt $size -and $Session.FocusNext -lt $Session.FocusAt.Count) {
            [void]$at.Add($Session.FocusAt[$Session.FocusNext]); [void]$path.Add($Session.FocusPath[$Session.FocusNext])
            $Session.FocusNext++
        }
    } else {
        $waiting = $Session.PendingAt.Count - $Session.Next
        $size = [math]::Max(1, [math]::Min(256, [int][math]::Ceiling($waiting / (4.0 * $Session.Threads))))
        while ($at.Count -lt $size -and $Session.Next -lt $Session.PendingAt.Count) {
            # -1 marks a folder that moved to the focus queue.
            if ($Session.PendingAt[$Session.Next] -ge 0) {
                [void]$at.Add($Session.PendingAt[$Session.Next]); [void]$path.Add($Session.PendingPath[$Session.Next])
            }
            $Session.Next++
        }
    }
    if ($at.Count -eq 0) { return $null }
    return @{ At = [int[]]$at.ToArray(); Path = [string[]]$path.ToArray() }
}

# Scan what is under folder Node first; everything else waits
# until that is done. Node 0 means no preference. The workers
# are not interrupted: what they hold, they finish.
function Set-SvScanFocus {
    param($Session, [int]$Node)

    if ($Session.Done -or $Session.Focus -eq $Node) { return }
    # What is left of the old focus queue rejoins the main one.
    for ($k = $Session.FocusNext; $k -lt $Session.FocusAt.Count; $k++) {
        [void]$Session.PendingAt.Add($Session.FocusAt[$k]); [void]$Session.PendingPath.Add($Session.FocusPath[$k])
    }
    $Session.FocusAt.Clear(); $Session.FocusPath.Clear()
    $Session.FocusNext = 0
    $Session.Focus = $Node
    if ($Node -le 0) { return }
    for ($k = $Session.Next; $k -lt $Session.PendingAt.Count; $k++) {
        $at = $Session.PendingAt[$k]
        if ($at -lt 0 -or -not (Test-SvUnder $Session $at $Node)) { continue }
        [void]$Session.FocusAt.Add($at); [void]$Session.FocusPath.Add($Session.PendingPath[$k])
        $Session.PendingAt[$k] = -1
    }
}

# Folders found so far, counting what the workers hold.
function Get-SvScanCount {
    param($Session)
    $count = $Session.Nodes.Count
    foreach ($job in $Session.Running) { $count += [int]$Session.Shared[$job.Slot] }
    return $count
}

# Move a scan forward without waiting: hand waiting folders to
# idle workers and take in what finished workers bring back.
# Returns $true when something came back. Sets Session.Done
# when nothing is waiting and no worker is busy.
function Step-SvScan {
    param($Session)

    if ($Session.Done) { return $false }
    # Keep a few more batches in flight than there are
    # threads, so a thread never sits idle.
    while ($Session.Running.Count -lt 2 * $Session.Threads) {
        $batch = Get-SvBatch $Session
        if ($null -eq $batch) { break }
        $Session.Serial++
        $slot = "w$($Session.Serial)"
        $ps = [powershell]::Create()
        $ps.RunspacePool = $Session.Pool
        [void]$ps.AddScript($Session.Worker).AddArgument($batch.Path).AddArgument($Session.PrefixLength).
        AddArgument($Session.KeepAll).AddArgument($Session.Top).AddArgument($Session.Budget).
        AddArgument($Session.Skip).AddArgument($Session.Shared).AddArgument($slot).AddArgument($Session.Mounts)
        $Session.Running.Add(@{ Shell = $ps; Handle = $ps.BeginInvoke(); At = $batch.At; Slot = $slot })
    }

    $finished = $false
    for ($r = $Session.Running.Count - 1; $r -ge 0; $r--) {
        $job = $Session.Running[$r]
        if (-not $job.Handle.IsCompleted) { continue }
        $finished = $true
        $Session.Running.RemoveAt($r)
        try {
            $parts = $job.Shell.EndInvoke($job.Handle)
            if ($job.Shell.Streams.Error.Count -gt 0) { throw $job.Shell.Streams.Error[0].Exception }
            if ($parts.Count -ne 1) { throw 'a scan worker returned no result' }
            Add-SvPart $Session $parts[0].psobject.BaseObject $job.At
        } finally {
            $job.Shell.Dispose()
            $Session.Shared.Remove($job.Slot)
        }
    }
    if ($Session.Running.Count -eq 0 -and $Session.FocusNext -ge $Session.FocusAt.Count) {
        # Done unless a real folder is still on the main queue.
        while ($Session.Next -lt $Session.PendingAt.Count -and $Session.PendingAt[$Session.Next] -lt 0) { $Session.Next++ }
        if ($Session.Next -ge $Session.PendingAt.Count) { $Session.Done = $true }
    }
    return $finished
}

# Stop a scan early: tell the workers to stop, wait for them,
# and free the threads. The session is not usable afterwards.
function Stop-SvScan {
    param($Session)

    if ($null -ne $Session.Shared) { $Session.Shared.Stop = $true }
    foreach ($job in $Session.Running) {
        try { [void]$job.Shell.EndInvoke($job.Handle) } catch { }
        $job.Shell.Dispose()
    }
    $Session.Running.Clear()
    if ($null -ne $Session.Pool) { $Session.Pool.Dispose(); $Session.Pool = $null }
    $Session.Stopped = $true
    $Session.Done = $true
}

# Turn a finished session into the scan result.
function Complete-SvScan {
    param($Session)

    if ($null -ne $Session.Pool) { $Session.Pool.Dispose(); $Session.Pool = $null }
    $nodes = $Session.Nodes
    $children = $Session.Children
    if (-not $Session.KeepAll) {
        # The report wants children only down to -Depth. A
        # folder with no files under it is left out, to match
        # the bash script, where find never lists it.
        for ($i = $nodes.Count - 1; $i -ge 1; $i--) {
            $n = $nodes[$i]
            if ($n.Depth -gt $Session.Depth -or $n.Files -le 0) { continue }
            $kids = $children[$n.Parent]
            if ($null -eq $kids) {
                $kids = [System.Collections.ArrayList]::new()
                $children[$n.Parent] = $kids
            }
            [void]$kids.Add($i)
        }
    }

    # Each walk kept its own largest files. The overall largest
    # are the best of those: by size, then by path.
    $order = [System.Collections.Generic.List[int]]::new()
    for ($k = 0; $k -lt $Session.TopSize.Count; $k++) { $order.Add($k) }
    $topSize = $Session.TopSize
    $topPath = $Session.TopPath
    $order.Sort([System.Comparison[int]] {
            param($a, $b)
            if ($topSize[$a] -ne $topSize[$b]) { return $topSize[$b].CompareTo($topSize[$a]) }
            return [string]::CompareOrdinal($topPath[$a], $topPath[$b])
        })
    $bigSize = [System.Collections.Generic.List[long]]::new()
    $bigPath = [System.Collections.Generic.List[string]]::new()
    for ($k = 0; $k -lt $order.Count -and $k -lt $Session.Top; $k++) {
        $bigSize.Add($topSize[$order[$k]])
        $bigPath.Add($topPath[$order[$k]])
    }

    return @{
        Root = $Session.Root; Nodes = $nodes; Children = $children; Skipped = $Session.Skipped
        ExtSize = $Session.ExtSize; ExtFiles = $Session.ExtFiles; BigSize = $bigSize; BigPath = $bigPath
        AllNode = $Session.AllNode; AllName = $Session.AllName; AllSize = $Session.AllSize
    }
}

# Scan one folder tree from start to finish. See
# New-SvScanSession for the parameters.
#   OnTick   called a few times a second with the folder count
#            and the session; returning $true cancels, and the
#            scan returns $null. Without it, progress goes to
#            the progress stream.
function Get-SvScan {
    param(
        [string]$Root, [bool]$KeepAll, [int]$Depth, [int]$Top, [scriptblock]$OnTick,
        [int]$Threads = 1, [int]$SplitAt = 0, $Known = $null, [int]$Budget = 2048
    )

    $session = New-SvScanSession $Root $KeepAll $Depth $Top $Threads $SplitAt $Known $Budget
    $threaded = $null -ne $session.Pool
    try {
        $clock = [System.Diagnostics.Stopwatch]::StartNew()
        $nextTick = 1000
        if ($OnTick) { $nextTick = 0 }
        while (-not $session.Done) {
            $came = Step-SvScan $session
            if ($clock.ElapsedMilliseconds -ge $nextTick) {
                $count = Get-SvScanCount $session
                if ($OnTick) {
                    $nextTick = $clock.ElapsedMilliseconds + 200
                    if (& $OnTick $count $session) {
                        Stop-SvScan $session
                        return $null
                    }
                } else {
                    $nextTick = $clock.ElapsedMilliseconds + 1000
                    Write-Progress -Activity "Scanning $Root" -Status "$count folders found"
                }
            }
            if (-not $came -and -not $session.Done) { Start-Sleep -Milliseconds 15 }
        }
        if ($threaded -and -not $OnTick) { Write-Progress -Activity "Scanning $Root" -Completed }
        return Complete-SvScan $session
    } catch {
        # A failed worker: stop the others before passing it on.
        Stop-SvScan $session
        throw
    }
}

# ---------------------------------------------------------------------------
# Trees for the interactive view. These need storage-view-ui.ps1
# loaded too (Set-UiTreeOrder, Format-Size).
# ---------------------------------------------------------------------------

# What the ".. up" row does at the top of a scan: scan the
# parent folder, or at a drive root on Windows list the drives.
function Get-SvUpTarget([string]$Root) {
    $parent = [System.IO.DirectoryInfo]::new($Root).Parent
    if ($null -eq $parent) {
        if ($IsWindows) { return @{ Kind = 'drives'; Path = ''; Label = 'the list of drives' } }
        return $null
    }
    # The row is narrow, so it shows the folder's name only.
    # The detail line has the full path.
    return @{ Kind = 'scan'; Path = $parent.FullName; Label = "$($parent.Name) (new scan)" }
}

# A scan result as the tree the view works on.
function New-SvTree($Scan) {
    # Largest first, for the files panel.
    $count = $Scan.AllSize.Count
    $keys = [long[]]::new($count)
    $order = [int[]]::new($count)
    for ($k = 0; $k -lt $count; $k++) { $keys[$k] = - $Scan.AllSize[$k]; $order[$k] = $k }
    [Array]::Sort($keys, $order)
    $tree = @{
        Nodes     = $Scan.Nodes
        Children  = $Scan.Children
        Sep       = [string][System.IO.Path]::DirectorySeparatorChar
        BigNode   = [int[]]@($order | ForEach-Object { $Scan.AllNode[$_] })
        BigName   = [string[]]@($order | ForEach-Object { $Scan.AllName[$_] })
        BigSize   = [long[]]@($order | ForEach-Object { $Scan.AllSize[$_] })
        ItemCache = @{}
        Mode      = 'folders'
        Root      = $Scan.Root
        Up        = Get-SvUpTarget $Scan.Root
        Notes     = @{}
        Scan      = $Scan
        Open      = @{}
        Spin      = 0
    }
    Set-UiTreeOrder $tree
    return $tree
}

# The drives as a tree: one block per drive, sized by used
# space. Nothing is scanned until a drive is opened.
function New-SvDriveTree {
    $nodes = [System.Collections.Generic.List[SvNode]]::new()
    $top = [SvNode]::new()
    $top.Name = 'Drives'
    $top.Parent = -1
    $nodes.Add($top)
    $kids = [System.Collections.Generic.List[int]]::new()
    $notes = @{}
    foreach ($d in [System.IO.DriveInfo]::GetDrives()) {
        if (-not $d.IsReady) { continue }
        $used = [long]($d.TotalSize - $d.TotalFreeSpace)
        $n = [SvNode]::new()
        $n.Name = $d.Name
        $n.Parent = 0
        $n.Depth = 1
        $n.Size = $used
        $n.OwnSize = $used
        $n.Files = 1
        $n.OwnFiles = 1
        $nodes.Add($n)
        $kids.Add($nodes.Count - 1)
        $notes[$nodes.Count - 1] = "$(Format-Size $d.TotalFreeSpace) free of $(Format-Size $d.TotalSize)"
        $top.Size += $used
        $top.Files++
    }
    $children = [System.Collections.Generic.Dictionary[int, System.Collections.Generic.List[int]]]::new()
    $children[0] = $kids
    $tree = @{
        Nodes = $nodes; Children = $children; Sep = [string][System.IO.Path]::DirectorySeparatorChar
        BigNode = [int[]]@(); BigName = [string[]]@(); BigSize = [long[]]@()
        ItemCache = @{}; Mode = 'drives'; Root = ''; Up = $null; Notes = $notes; Scan = $null; Open = @{}; Spin = 0
    }
    Set-UiTreeOrder $tree
    return $tree
}

# The tree of a scan that is still running, for the view to
# draw and move around in. It shares the session's folder
# list, so it grows as the scan does. Spin turns the spinner
# shown on folders that still have something waiting (Open).
function New-SvLiveTree($Session) {
    return @{
        Nodes     = $Session.Nodes
        Children  = $Session.Children
        Sep       = [string][System.IO.Path]::DirectorySeparatorChar
        BigNode   = [int[]]@()
        BigName   = [string[]]@()
        BigSize   = [long[]]@()
        ItemCache = @{}
        Mode      = 'scanning'
        Root      = $Session.Root
        Up        = $null
        Notes     = @{}
        Scan      = $null
        Open      = $Session.Open
        Spin      = 0
    }
}

# Begin what the view asked for (State.Request). Returns
# @{ Tree; Message; CameFrom; Session; Where; Below }.
#   Tree     the tree to show now: a new one when the answer
#            was instant, the same object otherwise.
#   Session  a running scan (New-SvScanSession) when the
#            request needs one; finish it with
#            Complete-SvRequest. $null otherwise.
#   CameFrom the folder the user came up from, so the view can
#            point at it.
# Requests:
#   scan    show Path. Instant when it was scanned before in
#           this session; otherwise scan it, reusing earlier
#           scans of folders below it.
#   rescan  scan the current top folder again from the disk.
#   drives  list the drives.
function Start-SvRequest {
    param($Request, $Tree, $Cache, [int]$Threads)

    $result = @{ Tree = $Tree; Message = ''; CameFrom = ''; Session = $null; Where = ''; Below = @() }
    $fresh = $Request.Kind -eq 'rescan'
    if ($Request.Kind -eq 'drives' -or ($fresh -and $Tree.Mode -eq 'drives')) {
        $result.Tree = New-SvDriveTree
        return $result
    }
    $where = $Request.Path
    if ($fresh) { $where = $Tree.Root }
    # One spelling per folder, so the cache finds it again.
    $where = [System.IO.Path]::GetFullPath($where)
    $cameFrom = ''
    if ($Tree.Mode -eq 'folders' -and -not $fresh) { $cameFrom = Split-Path -Leaf $Tree.Root }
    if (-not $fresh -and $Cache.ContainsKey($where)) {
        $result.Tree = $Cache[$where]
        $result.CameFrom = $cameFrom
        return $result
    }
    if (-not (Test-Path -LiteralPath $where -PathType Container)) {
        $result.Message = "Folder not found: $where"
        return $result
    }

    # Finished scans of folders below this one: reused, or on
    # a rescan thrown away.
    $sep = [string][System.IO.Path]::DirectorySeparatorChar
    $under = $where
    if (-not $under.EndsWith($sep)) { $under += $sep }
    $how = [System.StringComparison]::OrdinalIgnoreCase
    if ($IsLinux) { $how = [System.StringComparison]::Ordinal }
    $known = New-SvPathMap
    $below = [System.Collections.Generic.List[string]]::new()
    foreach ($key in @($Cache.Keys)) {
        if (-not $key.StartsWith($under, $how)) { continue }
        $below.Add($key)
        if (-not $fresh) { $known[$key] = $Cache[$key].Scan }
    }
    try {
        $result.Session = New-SvScanSession $where $true 1 1 $Threads 0 $known
    } catch {
        # A scan that fails keeps the view the user had.
        $result.Message = "Could not scan ${where}: $($_.Exception.Message)"
        return $result
    }
    $result.Where = $where
    $result.Below = $below
    $result.CameFrom = $cameFrom
    return $result
}

# Finish a request whose scan has run to the end: build the
# tree and put it in the session's cache. The scans it reused
# are part of it now, so they leave the cache. The cache is
# only changed here, so a cancelled scan leaves it alone.
function Complete-SvRequest {
    param($Started, $Cache)

    $tree = New-SvTree (Complete-SvScan $Started.Session)
    foreach ($key in $Started.Below) { [void]$Cache.Remove($key) }
    $Cache[$Started.Where] = $tree
    return $tree
}

# Start-SvRequest and Complete-SvRequest in one call that
# waits for the scan. OnTick as in Get-SvScan. Returns
# @{ Tree; Message; CameFrom }.
function Resolve-SvRequest {
    param($Request, $Tree, $Cache, [int]$Threads, [scriptblock]$OnTick)

    $started = Start-SvRequest $Request $Tree $Cache $Threads
    $result = @{ Tree = $started.Tree; Message = $started.Message; CameFrom = $started.CameFrom }
    $session = $started.Session
    if ($null -eq $session) { return $result }
    try {
        $clock = [System.Diagnostics.Stopwatch]::StartNew()
        $nextTick = 0
        while (-not $session.Done) {
            $came = Step-SvScan $session
            if ($OnTick -and $clock.ElapsedMilliseconds -ge $nextTick) {
                $nextTick = $clock.ElapsedMilliseconds + 200
                if (& $OnTick (Get-SvScanCount $session) $session) {
                    Stop-SvScan $session
                    $result.Tree = $Tree
                    $result.Message = 'Scan cancelled.'
                    $result.CameFrom = ''
                    return $result
                }
            }
            if (-not $came -and -not $session.Done) { Start-Sleep -Milliseconds 15 }
        }
        $result.Tree = Complete-SvRequest $started $Cache
    } catch {
        Stop-SvScan $session
        $result.Tree = $Tree
        $result.Message = "Could not scan $($started.Where): $($_.Exception.Message)"
        $result.CameFrom = ''
    }
    return $result
}
