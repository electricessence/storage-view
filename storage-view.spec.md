# storage-view

## Purpose

Tell a person where most of the disk space under a folder is, the way
WinDirStat does, as a plain-text report from one script with nothing to
install.

The report has three parts: the folder tree ranked by size, the largest
files, and the file types that take the most space.

The PowerShell script also has an interactive mode: a full-screen view
of blocks sized by share of space, with a ranked list beside them, that
the user zooms into folder by folder.

## Language

Two scripts with the same report: `storage-view.ps1` (PowerShell 7) and
`storage-view.sh` (Bash with GNU `find` and `awk`).

On Windows, prefer the PowerShell script. It reads the file system
directly and is much faster than `find` under Git Bash (3 seconds
against 44 on one 10,000-file folder).

The PowerShell script is the main version: it runs on Windows, and on
macOS or Linux wherever PowerShell 7 is installed. The bash script is
the plain report only and gets no new features.

The PowerShell script loads its helper files from its own folder:

- `storage-view-ui.ps1`: formatting, block layout, key handling and
  screen drawing. It touches neither the console nor the disk.
- `storage-view-scan.ps1`: the scan, as a session that moves forward a
  step at a time, and what the interactive view does when it needs
  another scan. It only reads the disk.

- `storage-view-screen.ps1`: the interactive view's screen loop. It is the
  only file that touches the console, and is loaded only for
  `-Interactive`.

All hold functions only. `tests/run-tests.ps1` runs the first two
directly; the screen loop needs a real terminal and is not covered.

## Parameters

| PowerShell | Bash | Default | Meaning |
| --- | --- | --- | --- |
| `Path` (position 0) | `path` (positional) | `.` | Folder to scan. |
| `-Depth n` | `--depth n` | `2` | Folder levels to show below the scanned folder. Whole number, 1 or more. |
| `-Top n` | `--top n` | `10` | Rows shown per folder, and rows in the file and file-type lists. Whole number, 1 or more. |
| `-MinPercent n` | `--min-percent n` | `1` | Rows below this share of the total are folded into one row. 0 to 100, decimals allowed. |
| `-NoAnimation` | none | off | With `-Interactive`: no zoom animation when opening a folder or going up. |
| `-Threads n` | none | `3` | Threads that scan at once, 1 to 64. Never more than the machine's processors by default. |
| `-Interactive` | none | off | Show the interactive view instead of the report. PowerShell only. |
| `-NoMouse` | none | off | With `-Interactive`: do not react to mouse clicks. Clicks are on by default on Windows. |
| | `-h`, `--help` | | Print usage and exit 0. |

`Depth`, `Top` and `MinPercent` are still checked in interactive mode
but have no effect there.

## Requirements

- R1. Scan every file under the folder, including hidden and system
  files.
- R2. Count each file's logical size (its length in bytes), not the
  space it occupies on disk.
- R3. Never follow folder links (symlinks, junctions, mount points), so
  nothing is counted twice and the scan cannot loop. PowerShell: a
  folder counts as a link only when the file system says where it
  points. Folders that are merely marked special, such as OneDrive's,
  point nowhere and are scanned as ordinary folders.
- R3a. PowerShell on Linux and macOS: the scan stays on the filesystem
  it started on. A folder where another filesystem is attached
  (`/proc`, another disk, `/Volumes/...`) is not walked. On Windows
  such places are links, covered by R3.
- R4. A folder that cannot be read is skipped and counted. The scan
  continues.
- R5. Print the scanned folder and the total size and file count.
- R6. Print the folder tree to `Depth` levels. Each row shows the share
  of the total, the size, a 20-character bar and the name, indented two
  spaces per level. Rows under one folder are sorted largest first, ties
  by name.
- R7. Under each folder, show at most `Top` rows, and only rows at or
  above `MinPercent`. Fold the rest into one `(N smaller items)` row.
  Files sitting directly in a folder appear as one `(files here)` row
  and are ranked like a folder. Folders with no files under them are
  left out.
- R8. Print the `Top` largest files, with paths relative to the scanned
  folder.
- R9. Print the `Top` file types by total size, with a file count. The
  type is the text from the last dot in the name, lower-cased. A name
  with no dot, a leading dot only, or a trailing dot is `(none)`.
- R10. If any folder was skipped, end with a note giving the count.
- R11. Both scripts print the same report for the same folder, apart
  from the path style (`\` or `/`) and the form of the scanned folder's
  own path.

## Scanning on several threads

- R4a. PowerShell only. One thread walks the top of the tree until
  enough folders are waiting (four per thread). A fixed set of
  `Threads` workers then takes those folders in batches. A worker
  walks a limited number of folders and hands back the ones it did not
  reach, which rejoin the queue, so no worker starts workers of its own
  and one very large sub-folder still gets shared out.
- R4b. The result does not depend on the number of threads or on the
  order folders are walked in. Where files tie on size at the end of
  the largest-files list, the path that sorts first is kept. (Before
  threads were added, the first one met was kept, so on such a tie the
  list can name a different file than it used to.)
- R4c. A tree too small to fill the queue is scanned on one thread.

The default is 3 because that measured fastest: on an 81,000-file
folder, 2.5 s on one thread, 1.6 s on three, 1.9 s on eight. Scanning
is mostly waiting on the disk, so more threads add contention.

## Interactive mode

`-Interactive` takes over the terminal window and stays until the user
quits. The scan starts at once and the view is usable while it runs
(R14d). It only reads: it never deletes, moves or opens
anything.

- R12. The screen has, top to bottom: a line with the current folder
  and its size; the blocks on the left with the list on the right; a
  detail line; a line naming the keys.
- R13. Blocks: one per row of the current folder, area in proportion to
  size, laid out to be wider than tall so names fit. They show what is
  biggest at a glance and are not exact. Rows under 2% of the folder are
  drawn as one grey `(N smaller)` block when there are two or more.
- R14. List: every row of the current folder, largest first, with share
  and size. It scrolls. Its first row is `.. up to <where>`: the parent
  inside a sub-folder; at the scanned folder itself, the folder above
  it; at a drive root on Windows, the list of drives.
- R14a. Going up from the scanned folder scans the folder above it.
  The part already scanned is reused, not walked again. The screen
  shows a running folder count, and Escape or Q cancels and returns to
  the previous view. Afterwards the folder just left is the selected
  row.
- R14b. The list of drives shows each ready drive as a block sized by
  used space, with free and total space on the detail line. It scans
  nothing. Opening a drive scans it.
- R14c. Every finished scan is kept in memory while the view is open.
  Returning to a folder or drive scanned earlier is instant. Kept
  results do not notice changes on disk. R scans the current top
  folder again from the disk and replaces what was kept; in the list
  of drives it refreshes the list.
- R14d. A scan does not block the view. While it runs, the screen
  shows the tree found so far, with every folder's size current, and
  the user can move around in it exactly as afterwards: open folders,
  go up, click. Nothing found is thrown away by moving around. The top
  line says `scanning`, with the folder count. A folder that still has
  something waiting to be scanned, at any depth, has a turning spinner
  (`| / - \`) in front of its name, and is listed even before a file
  has been found in it. This covers the first scan, going up and R.
- R14e. In the list, a hidden folder's name is grey and a system
  folder has an `S` in its colour swatch. Both stay listed and
  counted. The detail line says `hidden` or `system` for the
  highlighted row. On macOS and Linux a name starting with a dot
  counts as hidden.
- R14f. Each frame rewrites every row once, left to right, and erases
  the rest of the row. The screen is never cleared between frames, so
  it does not flicker.
- R14g. Zoom animation, an extra that `-NoAnimation` turns off.
  Opening a folder: every other block turns grey, and the folder's
  block, keeping its own colour and showing its name and size, grows
  over six frames to fill the map. Only then do the folder's own
  blocks appear, in fresh colours. Going up plays it backwards: the
  map, in that folder's colour, shrinks into the folder's block, then
  the other colours return. The grey keeps the old colours from being
  mistaken for the new ones. Folders drawn inside the
  `(N smaller)` block, and moves that need a new scan, are not
  animated.
- R14h. The scan follows the view. Folders under the one on screen are
  scanned first; the rest wait in the queue and are scanned once those
  are done. Workers are not interrupted, so up to a few thousand
  folders already handed out finish first. A folder that has not been
  reached yet can be opened: that moves the scan there, and it fills
  in.
- R14i. While a scan runs: Backspace and Escape go up as usual, and at
  the top folder they cancel the scan (the first scan: leave the tool;
  a later one: back to the previous view, the cache untouched). F and
  R answer that they are available when the scan finishes. The rows
  re-sort as sizes grow; the highlight stays on its folder. A folder
  that turns out to hold no files drops off the list when its scan
  ends; if it was highlighted, the highlight stays at that place in
  the list.
- R14j. A link, or a folder on another filesystem, is listed with a
  yellow name: `name -> target`, or `name (another filesystem)`. It
  shows `link` where the size would be and adds nothing to any total.
  Opening it follows it on request: when the target is inside the scan
  the view goes there; otherwise the target is scanned as a new top
  folder (R14a's rules apply, so it is kept and reused like any scan).
- R14k. The folder names in the top line can be clicked. A click on
  one goes straight to that folder, with the folder on the way back
  down selected.
- R15. Keys: Up and Down move a highlight through the list, and the
  matching block lights up. Nothing is highlighted until the first Up
  or Down. Enter opens the highlighted folder, or goes up on the
  `.. up` row. Backspace or Escape goes up one level and highlights the
  folder just left. F swaps the list for the largest files under the
  highlighted row (under the current folder when nothing is
  highlighted). R rescans (R14c). Q or Ctrl+C quits. Left and Right do
  nothing.
- R16. Mouse, on Windows unless `-NoMouse`: a click on a block or a
  list row opens it at once and never moves the highlight. A click on
  the `.. up` row, or on Backspace, F, Q or R in the key line, does
  what that key does. The mouse's back button does what Backspace
  does while the terminal window has focus, except that during the
  first scan it never cancels the scan from the top folder.
- R17. On quit, and on any error, the terminal is put back as it was:
  the previous screen contents, the cursor, Ctrl+C and the console
  input mode.
- R18. A window under 60 columns by 15 rows shows one line asking for a
  larger window. Resizing redraws.

## Installing

`install.ps1` makes `storage-view` a command in any folder, for the current
user only.

- I1. Copy the four `.ps1` files of the tool and the licence to
  `-Destination` (default: `%LOCALAPPDATA%\Programs\storage-view` on
  Windows, `~/.local/share/storage-view` elsewhere). Running again
  replaces them.
- I2. Put that folder on PATH unless `-NoPath`: on Windows the user PATH,
  leaving other entries unexpanded; elsewhere one marked line in the
  PowerShell profile.
- I3. `-Uninstall` removes only the files it installs. The folder and the
  PATH entry go only when nothing else is left in the folder.

## Output
Report mode prints plain text on stdout. Names are printed as they are, except
control characters, which show as `?`. Sizes use 1024-based units with one
decimal place (`B`, `KB`, `MB`, `GB`, `TB`, `PB`).

```text
Storage view: C:\work\project
Total: 6.1 MB in 20 files

Folders (depth 2, top 10 per folder, share of total)
100.0%     6.1 MB  [####################]  C:\work\project
 46.7%     2.9 MB  [#########...........]    big
 46.7%     2.9 MB  [#########...........]      deep
  0.0%     1.3 KB  [....................]      (1 smaller item)
 21.8%     1.3 MB  [####................]    mid
 14.0%   878.9 KB  [###.................]      a b
  7.8%   488.3 KB  [##..................]      (files here)
  3.1%   195.3 KB  [#...................]    (files here)

Largest files
 46.7%     2.9 MB  big\deep\deeper\blob.BIN
 14.0%   878.9 KB  mid\a b\video.tar.gz

File types
 46.7%     2.9 MB  .bin (1 file)
 14.0%   878.9 KB  .gz (1 file)
```

Progress goes to the progress stream (PowerShell) or stderr (Bash, one
line per 250,000 files), never to stdout.

## Errors

All errors print `Error: <reason>` to stderr, print no report, and exit
with code 1.

- E1. The path does not exist or is not a folder: the message names the
  path.
- E2. `Depth` or `Top` is less than 1 (PowerShell rounds a
  fraction to a whole number first; Bash rejects it), or
  `MinPercent` is outside 0 to 100: the message names the option and
  the value.
- E3. Bash only: an unknown option, or an option with no value.
- E4. Bash only: `find` has no `-printf` (not GNU find).

- E5. PowerShell only, before any scanning: `-Interactive` with input
  or output redirected gives `-Interactive needs a terminal`; in a host
  without colour escape codes it gives `-Interactive needs a terminal
  that supports colour escape codes`.
- E6. PowerShell only: `-NoMouse` without `-Interactive`.
- E8. PowerShell only: `-Threads` outside 1 to 64.
- E9. PowerShell only: a scan worker fails. The script stops with the
  worker's error and exit code 1; in the interactive view the previous
  view stays and the error shows on the detail line.
- E7. PowerShell only: the interactive view fails while running. The
  terminal is restored first, then the message is printed.

Unreadable folders are not errors (R4). The exit code is still 0.

## Examples

```powershell
pwsh storage-view.ps1 C:\
pwsh storage-view.ps1 $HOME -Depth 3 -Top 5
pwsh storage-view.ps1 C:\ -Interactive
pwsh tests/run-tests.ps1
```

```bash
bash storage-view.sh /var --depth 3 --top 5
bash storage-view.sh . --min-percent 0
```

## Limits

- Linux and macOS: run there under PowerShell 7, and the tests pass on
  both in CI. The interactive screen is not covered by them. Mouse
  clicks and the list of drives are Windows-only.
- After following a link to a target outside the scan, going up leads
  to the target's own parent, not back to the link.
- Sizes are logical. Compressed, sparse and cloud-only files (OneDrive
  placeholders) show their full length, and a file with several hard
  links is counted once per link. The total can be larger than what the
  drive reports as used.
- A full system drive takes minutes, and protected folders need an
  elevated shell to be counted.
- Bash: a file whose name contains a line break is counted wrongly or
  not at all. A linked file is not counted; PowerShell counts it as a
  file of zero bytes, so file counts can differ.
- Interactive mode: the largest-files panel only knows files of 1 MB
  or more. Every such file is kept in memory for the session.
- Interactive mode: mouse clicks change the console's input mode while
  the view is open. `-NoMouse` leaves it alone. Mouse is Windows only.
- Interactive mode: kept scans use memory for as long as the view is
  open, roughly in proportion to the number of folders scanned.
- With several threads, progress shows a folder count that can lag a
  little behind the real one. Sizes on screen grow in steps, as
  workers hand results back.
- Interactive mode: changing the folder in view with a very long
  queue (hundreds of thousands of folders waiting) re-sorts that queue,
  which can pause the screen for a moment.
- Interactive mode: control characters in names are shown as `?`.
  Double-width characters (CJK, emoji) are counted as one cell, so a
  row holding them can run a little past its column.
- Interactive mode: Ctrl+Break, closing the window or killing the
  process skips the restore. Start a new terminal tab if that happens.
- The tests cover the helpers and the report. The live key loop needs a
  real terminal and is not covered by them.
- Opening a folder that has been removed since the scan shows
  `Folder not found` and keeps the current view.
- When several files or folders tie at the cut-off, which one makes the
  list can differ between the two scripts.
