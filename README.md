# storage-view

<picture><img alt="storage-view: pure PowerShell, fast and easy." src="docs/images/hero.svg" width="100%"></picture>

[![tests](https://github.com/electricessence/storage-view/actions/workflows/tests.yml/badge.svg)](https://github.com/electricessence/storage-view/actions/workflows/tests.yml)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
[![PowerShell 7+](https://img.shields.io/badge/PowerShell-7%2B-5391FE.svg)](https://learn.microsoft.com/powershell/scripting/install/installing-powershell)

**Fast. Easy to use. Loads as you watch. Pure PowerShell.**

Find out where the space on a disk went, without leaving the terminal. It
works in the spirit of WinDirStat and ncdu, as a few plain `.ps1` files.

- **Fast:** a multi-threaded scan. In our measurement, an 81,000-file folder
  took 1.6 seconds.
- **Easy to use:** one command to start, arrow keys or the mouse to explore,
  and every key is named on screen.
- **Loads dynamically:** the view opens at once and fills in while the scan
  runs. Open folders and move around without waiting; the folder you are
  looking at is scanned first.
- **Pure PowerShell:** no modules to install, no binaries, nothing to build.

<picture><img alt="The interactive view: folders as coloured blocks sized by space used, beside a ranked list." src="docs/images/screenshot.svg" width="100%"></picture>

- **Interactive view:** blocks sized by share of space, with a ranked list
  beside them. Open a folder to zoom in, go back up, and follow links.
- **Plain-text report:** the folder tree ranked by size, the largest files,
  and the file types that take the most space.
- **Read-only:** it never deletes, moves or opens anything.

## Install

```sh
git clone https://github.com/electricessence/storage-view.git
cd storage-view
```

```powershell
pwsh install.ps1
```

Then, in a new PowerShell terminal, from any folder:

```powershell
storage-view -Interactive        # this folder
storage-view C:\ -Depth 3        # report
```

It copies the scripts to a folder of your own and adds it to your PATH (on
Linux and macOS, through a line in your PowerShell profile). No administrator
rights are needed. To update, `git pull` and install again; to remove it, run
`pwsh install.ps1 -Uninstall`. `-Destination` picks another folder, and
`-NoPath` leaves PATH alone.

## Run without installing

```powershell
pwsh storage-view.ps1 $HOME -Interactive   # interactive view
pwsh storage-view.ps1 C:\                  # report
pwsh storage-view.ps1 $HOME -Depth 3 -Top 5
```

Keep the four `.ps1` files together: `storage-view.ps1` loads the other three
from its own folder.

## Requirements

PowerShell 7 or later, on Windows, Linux or macOS. Nothing else. Mouse clicks
and the list of drives are Windows-only.

No PowerShell? [`storage-view.sh`](storage-view.sh) is an optional bash port of
the report only (GNU `find` and `awk`): `bash storage-view.sh /var --depth 3`.

## The report

```text
Storage view: C:\work\project
Total: 6.1 MB in 20 files

Folders (depth 2, top 10 per folder, share of total)
100.0%     6.1 MB  [####################]  C:\work\project
 46.7%     2.9 MB  [#########...........]    big
 46.7%     2.9 MB  [#########...........]      deep
  0.0%     1.3 KB  [....................]      (1 smaller item)
 21.8%     1.3 MB  [####................]    mid
...

Largest files
 46.7%     2.9 MB  big\deep\deeper\blob.BIN
...

File types
 46.7%     2.9 MB  .bin (1 file)
...
```

## Keys

| Key | What it does |
| --- | --- |
| Up / Down | Move through the list. |
| Enter | Open the highlighted folder. |
| Backspace / Escape | Go up one level. Above the scanned folder, this scans the parent. |
| F | Swap the folder list for the largest files. |
| R | Rescan from the disk. |
| Q / Ctrl+C | Quit. |

On Windows, you can also click a block, a list row, a folder name in the top
line, or a key hint. The mouse's back button goes up one level.

## Options

| Option | Default | Meaning |
| --- | --- | --- |
| `Path` | `.` | Folder to scan. |
| `-Depth n` | `2` | Folder levels shown in the report. |
| `-Top n` | `10` | Rows per folder and per list. |
| `-MinPercent n` | `1` | Smaller rows are folded into one. |
| `-Threads n` | `3` | Scan threads. |
| `-Interactive` | off | The interactive view. |
| `-NoMouse` | off | Ignore mouse clicks. |
| `-NoAnimation` | off | No zoom animation. |

## Good to know

- Sizes are file lengths, not space on disk, so cloud-only and compressed
  files show at full size.
- Links are listed but not counted twice. Folders that cannot be read are
  skipped and reported; run elevated to count protected folders.
- Results kept while the view is open do not notice changes on disk until
  you press R.

The full behaviour, every error and the known limits are in the
[specification](storage-view.spec.md).

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md) for the layout of the code and how to
test it.

## License

[MIT](LICENSE)
