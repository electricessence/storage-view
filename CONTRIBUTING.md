# Contributing

## Files

| File | What it holds |
| --- | --- |
| `storage-view.ps1` | Options and the report. |
| `install.ps1` | Install and uninstall. A new script the tool loads must be added to its `$files`. |
| `storage-view-screen.ps1` | The interactive screen loop. The only file that touches the console. |
| `storage-view-ui.ps1` | What to draw and what each key does. No console or disk access. |
| `storage-view-scan.ps1` | The threaded scan and the in-session cache. Reads the disk only. |
| `storage-view.sh` | The report in bash. Same output as the PowerShell report. |
| `storage-view.spec.md` | The specification: every option, requirement, error and known limit. |
| `tests/run-tests.ps1` | The tests. |
| `docs/make-screenshot.ps1` | Draws the README screenshot from an invented drive. |

## Where to change what

| I want to change... | File | Look at |
| --- | --- | --- |
| Block colours | `storage-view-ui.ps1` | `$script:UiHues`, `$script:UiFoldHue`; link and hidden colours are in `Get-Frame` |
| How wide or tall blocks are | `storage-view-ui.ps1` | `$script:UiWide`, `Get-TreemapLayout` |
| When small folders merge into one block | `storage-view-ui.ps1` | `Get-FoldStart` (the 2% rule) |
| Which rows a folder shows, and their labels | `storage-view-ui.ps1` | `Get-ViewItems` |
| Where things sit on screen | `storage-view-ui.ps1` | `Get-UiGeometry`, `Get-Frame`, `$script:UiMinWidth` |
| A key, or what it does | `storage-view-ui.ps1` | `ConvertTo-UiKey` (key to action), `Step-State` (what the action does), `Get-UiHints` (the key line) |
| What a click lands on | `storage-view-ui.ps1` | `Get-UiHit`, `Open-UiItem` |
| The zoom animation | `storage-view-ui.ps1`, `storage-view-screen.ps1` | `Get-UiZoomSteps` and the `Zoom` part of `Get-Frame`; frame count and pause are in `Start-SvView` |
| How frames reach the terminal without flicker | `storage-view-ui.ps1` | `ConvertTo-UiRows` |
| Terminal set-up, mouse, reading keys | `storage-view-screen.ps1` | `Start-SvView`, `Read-UiAction` |
| What is counted, links, other filesystems | `storage-view-scan.ps1` | `Invoke-SvWalk`, `Get-SvMounts` |
| Threads, batching, scan order | `storage-view-scan.ps1` | `New-SvScanSession`, `Get-SvBatch`, `Step-SvScan`, `Set-SvScanFocus` |
| How results are combined | `storage-view-scan.ps1` | `Add-SvPart` |
| Going up, rescanning, the cache | `storage-view-scan.ps1` | `Start-SvRequest`, `Complete-SvRequest` |
| The report's layout | `storage-view.ps1` and `storage-view.sh` | Change both: a test checks they print the same |

## Three rules that are easy to break

- **`Invoke-SvWalk` must stand alone.** It is copied into the worker
  threads, so it cannot call other functions or use script variables.
- **In code that runs once per file or folder, avoid method calls on typed
  .NET collections** (`List[int].Add`, `Dictionary.ContainsKey`). From
  PowerShell they are several times slower and make threads wait on each
  other. Use `ArrayList` and hashtables there, as the walk does.
- **`storage-view-ui.ps1` never touches the console or the disk.** That is
  what lets the tests run it. Console code belongs in
  `storage-view-screen.ps1`.

## Tests

```powershell
pwsh tests/run-tests.ps1
```

They cover the block layout, key and click handling, drawing, the scan on
one thread against several, reuse of earlier scans, links, and that the
PowerShell and bash reports agree. The live screen loop needs a real
terminal and is not covered, so try your change in the interactive view too.

Every requirement in `storage-view.spec.md` has a number (R1, R14g, E5). A
change in behaviour should update the matching line there.
