# storage-view-screen.ps1 -- The interactive view of storage-view.ps1:
#                        the screen, the keyboard and the mouse.
# Usage: dot-source it, after storage-view-ui.ps1 and
#        storage-view-scan.ps1, then call Start-SvView.
# Spec:  storage-view.spec.md
#
# This is the only file that touches the console. What to draw
# and what a key does are decided in storage-view-ui.ps1; what a
# scan does, in storage-view-scan.ps1.

# One key press or mouse press as an action for Step-State.
# A terminal sends arrows and clicks as ESC plus a few more
# characters, so after an ESC the rest is collected for a
# moment. An ESC with nothing behind it is the Escape key.
function Read-UiAction {
    $none = @{ Key = ''; Col = -1; Row = -1 }
    $k = [Console]::ReadKey($true)
    if ($k.KeyChar -ne [char]27) {
        $control = [bool]($k.Modifiers -band [ConsoleModifiers]::Control)
        $none.Key = ConvertTo-UiKey $k.Key.ToString() $control $k.KeyChar
        return $none
    }
    $sequence = ''
    $wait = [System.Diagnostics.Stopwatch]::StartNew()
    while ($wait.ElapsedMilliseconds -lt 40) {
        if (-not [Console]::KeyAvailable) { Start-Sleep -Milliseconds 2; continue }
        $c = [Console]::ReadKey($true).KeyChar
        $sequence += $c
        if ($sequence.Length -ge 2 -and $c -match '[A-Za-z~]') { break }
        $wait.Restart()
    }
    if ($sequence -eq '') { $none.Key = 'Back'; return $none }
    return ConvertFrom-UiInput $sequence
}

# Run the interactive view on Root until the user quits.
# Returns $null, or the error that stopped it. The terminal is
# back as it was either way.
function Start-SvView {
    param([string]$Root, [int]$Threads, [bool]$NoMouse, [bool]$NoAnimation)
    $tree = $null
    $state = New-UiState
    # Every finished scan, by its top folder, for as long as
    # the view is open. Going back to one is instant, and a
    # scan of a folder above one reuses it.
    $cache = New-SvPathMap
    # A scan in progress (what Start-SvRequest returned), and
    # the tree and state to go back to if it is cancelled.
    $job = $null
    $fallback = $null

    $esc = [char]27
    $failure = $null
    $oldCtrlC = [Console]::TreatControlCAsInput
    $stdin = [IntPtr]::Zero
    $oldMode = [uint32]0
    $mouseOn = $false
    # The mouse's back button. Windows terminals do not pass it
    # on, so it is read from Windows while this window has focus.
    $buttons = $null
    $focused = $true
    $backWasDown = $false
    # Everything that changes the terminal happens inside this
    # try, and finally puts all of it back, on quit or error.
    try {
        if (-not $NoMouse -and $IsWindows) {
            # Ask the console to send mouse presses as text.
            # Quick Edit (0x40) must be off or the console keeps
            # clicks for itself; 0x80 lets that bit be changed;
            # 0x200 turns on escape-sequence input.
            try {
                $native = Add-Type -Namespace StorageView -Name NativeConsole -PassThru -MemberDefinition @'
[DllImport("kernel32.dll")] public static extern IntPtr GetStdHandle(int id);
[DllImport("kernel32.dll")] public static extern bool GetConsoleMode(IntPtr handle, out uint mode);
[DllImport("kernel32.dll")] public static extern bool SetConsoleMode(IntPtr handle, uint mode);
'@
                $stdin = $native::GetStdHandle(-10)
                if ($native::GetConsoleMode($stdin, [ref]$oldMode)) {
                    $newMode = ($oldMode -bor 0x280) -band (-bnot [uint32]0x40)
                    $mouseOn = $native::SetConsoleMode($stdin, $newMode)
                }
            } catch { $mouseOn = $false }
        }
        if ($mouseOn) {
            try {
                $buttons = Add-Type -Namespace StorageView -Name NativeMouse -PassThru -MemberDefinition @'
[DllImport("user32.dll")] public static extern short GetAsyncKeyState(int key);
'@
            } catch { $buttons = $null }
        }
        [Console]::TreatControlCAsInput = $true
        [Console]::Out.Write("$esc[?1049h$esc[?25l")
        # 1004: the terminal says when it gains or loses focus.
        if ($mouseOn) { [Console]::Out.Write("$esc[?1000h$esc[?1006h$esc[?1004h") }

        # The first scan. The view opens on it at once and
        # shows it as it grows.
        $job = @{ Session = (New-SvScanSession $Root $true 1 1 $Threads); Where = $Root; Below = @(); CameFrom = '' }
        $tree = New-SvLiveTree $job.Session

        $w = -1; $h = -1
        $dirty = $true
        $sinceFrame = [System.Diagnostics.Stopwatch]::StartNew()
        while (-not $state.Quit) {
            $nowW = [Console]::WindowWidth
            $nowH = [Console]::WindowHeight
            if ($nowW -ne $w -or $nowH -ne $h) { $w = $nowW; $h = $nowH; $dirty = $true }

            # A running scan moves forward a little on every
            # turn of this loop, between drawing and input.
            $came = $false
            if ($null -ne $job) {
                $came = Step-SvScan $job.Session
                if ($job.Session.Done) {
                    # Finished. The folder numbers stay the
                    # same, so the view stays where it is.
                    $tree = Complete-SvRequest $job $cache
                    $job = $null
                    $fallback = $null
                    Restore-UiSelection $tree $state
                    $dirty = $true
                } else {
                    # Scan what is on screen first.
                    Set-SvScanFocus $job.Session $state.Node
                    if ($sinceFrame.ElapsedMilliseconds -ge 150) { $tree.Spin++; $dirty = $true }
                }
            }

            if ($dirty) {
                if ($tree.Mode -eq 'scanning') {
                    # Sizes moved: sort the rows afresh, keep
                    # the highlight on its folder.
                    $tree.ItemCache.Clear()
                    Restore-UiSelection $tree $state
                }
                [Console]::Out.Write((Get-Frame $tree $state $w $h))
                $dirty = $false
                $sinceFrame.Restart()
            }
            # 5 is the back button; a negative answer means down.
            $backPressed = $false
            if ($null -ne $buttons) {
                $down = $buttons::GetAsyncKeyState(5) -lt 0
                $backPressed = $down -and -not $backWasDown -and $focused
                $backWasDown = $down
            }
            if ($backPressed) {
                # A stray thumb must not quit: during the first
                # scan, going up from the top would.
                if ($null -ne $job -and $null -eq $fallback -and $state.Node -eq 0) { continue }
                $action = @{ Key = 'Back'; Col = -1; Row = -1 }
            } else {
                if (-not [Console]::KeyAvailable) {
                    if ($null -eq $job) { Start-Sleep -Milliseconds 40 }
                    elseif (-not $came) { Start-Sleep -Milliseconds 10 }
                    continue
                }
                $action = Read-UiAction
            }
            if ($action.Key -eq '') { continue }
            if ($action.Key -eq 'FocusIn') { $focused = $true; continue }
            if ($action.Key -eq 'FocusOut') { $focused = $false; continue }
            $target = -1
            if ($action.Key -eq 'Click') {
                $target = Get-UiHit $tree $state $w $h $action.Col $action.Row
            }
            $before = $state.Clone()
            Step-State $tree $state $action.Key $w $h $target
            Save-UiSelection $tree $state
            $dirty = $true

            # Zoom animation, an extra: opening a folder grows
            # its block to fill the map; going up shrinks the
            # map back into that folder's block. That folder
            # keeps its colour throughout; the others are grey
            # meanwhile, so the old colours are not mistaken
            # for the new ones.
            if (-not $NoAnimation -and $null -eq $state.Request -and $state.Node -ne $before.Node) {
                $geo = Get-UiGeometry $w $h
                $full = [pscustomobject]@{ X = 0; Y = 0; W = $geo.MapW; H = $geo.MapH }
                $down = $tree.Nodes[$state.Node].Parent -eq $before.Node
                $moved = if ($down) { $state.Node } else { $before.Node }
                $shown = if ($down) { $before } else { $state }
                $slot = Get-UiZoomRect $tree $shown $w $h $moved
                if ($null -ne $slot) {
                    $steps = if ($down) { Get-UiZoomSteps $slot $full 6 } else { Get-UiZoomSteps $full $slot 6 }
                    $label = $tree.Nodes[$moved].Name
                    $size = Format-Size $tree.Nodes[$moved].Size
                    foreach ($rect in $steps) {
                        [Console]::Out.Write((Get-Frame $tree $shown $w $h @{ Rect = $rect; Label = $label; Text = $size; Hue = $slot.Hue }))
                        Start-Sleep -Milliseconds 25
                    }
                }
            }

            # The view asked for something outside the tree.
            $request = $state.Request
            $state.Request = $null
            if ($null -eq $request) { continue }
            if ($null -ne $job) {
                if ($request.Kind -ne 'cancel') {
                    $state.Message = 'Wait for the scan to finish, or press Escape at the top folder to cancel it.'
                    continue
                }
                # Escape at the top of a running scan: stop it.
                # The first scan has nothing to go back to.
                Stop-SvScan $job.Session
                $job = $null
                if ($null -eq $fallback) { $state.Quit = $true; continue }
                $tree = $fallback.Tree
                $state = $fallback.State
                $state.Message = 'Scan cancelled.'
                $fallback = $null
                continue
            }
            if ($request.Kind -eq 'cancel') { continue }
            $started = Start-SvRequest $request $tree $cache $Threads
            if ($started.Message) { $state.Message = $started.Message }
            if ($null -ne $started.Session) {
                # A new scan: show it at once, as it grows.
                $fallback = @{ Tree = $tree; State = $state.Clone() }
                $job = $started
                $tree = New-SvLiveTree $job.Session
            } elseif ([object]::ReferenceEquals($started.Tree, $tree)) {
                continue
            } else {
                $tree = $started.Tree
            }
            # A new tree: start at its top, pointing at the
            # folder the user came up from, if any.
            $lit = $state.Lit
            $state = New-UiState
            $state.Lit = $lit
            Select-UiFolder $tree $state $started.CameFrom $w $h
        }
    } catch {
        # Kept for after the restore: anything printed now
        # would vanish with the alternate screen.
        $failure = $_
    } finally {
        # Leaving in the middle of a scan: stop its workers.
        if ($null -ne $job) { try { Stop-SvScan $job.Session } catch { } }
        if ($mouseOn) { [Console]::Out.Write("$esc[?1004l$esc[?1006l$esc[?1000l") }
        [Console]::Out.Write("$esc[0m$esc[?25h$esc[?1049l")
        [Console]::TreatControlCAsInput = $oldCtrlC
        if ($mouseOn) { [void]$native::SetConsoleMode($stdin, $oldMode) }
    }
    return $failure
}
