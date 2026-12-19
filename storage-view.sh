#!/usr/bin/env bash
# storage-view.sh -- Show which folders, files and file types
#                  use the most disk space under a folder.
# Usage: bash storage-view.sh [path] [--depth n] [--top n]
#        [--min-percent n]
# Output: plain-text report to stdout
# Exit:   0 on success; 1 on argument or path error
# Spec:   storage-view.spec.md
# Parity: storage-view.ps1

set -eu

usage() {
    echo "Usage: storage-view [path] [--depth n] [--top n] [--min-percent n]"
}

die() {
    echo "Error: $1" >&2
    exit 1
}

# ---------------------------------------------------------------------------
# Arguments (E1-E3)
# ---------------------------------------------------------------------------
path=.
depth=2
top=10
minp=1

while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --depth|--top|--min-percent)
            [ $# -ge 2 ] || die "$1 needs a value"
            case "$1" in
                --depth) depth=$2 ;;
                --top) top=$2 ;;
                --min-percent) minp=$2 ;;
            esac
            shift 2 ;;
        -*) die "unknown option: $1" ;;
        *) path=$1; shift ;;
    esac
done

case "$depth" in ''|*[!0-9]*|0) die "--depth must be 1 or more: $depth" ;; esac
case "$top" in ''|*[!0-9]*|0) die "--top must be 1 or more: $top" ;; esac
if ! [[ "$minp" =~ ^[0-9]+(\.[0-9]+)?$ ]] ||
   ! awk -v m="$minp" 'BEGIN { exit !(m <= 100) }'; then
    die "--min-percent must be between 0 and 100: $minp"
fi
[ -d "$path" ] || die "not a folder: $path"

root=$(CDPATH= cd -- "$path" && pwd -P)

# -printf is GNU only. Probe it, so a different find fails
# here with a clear message and not halfway through a scan.
find "$root" -maxdepth 0 -printf '' 2>/dev/null ||
    die "GNU find is required (find -printf is not supported here)"

errs=$(mktemp)
report=$(mktemp)
trap 'rm -f "$errs" "$report"' EXIT

# ---------------------------------------------------------------------------
# Scan and report (R1-R9)
# ---------------------------------------------------------------------------
# find lists every file as "size<TAB>path". It does not follow
# links and stays on one filesystem. awk does the adding up.
# find exits non-zero on any unreadable folder; that is counted
# below, not treated as failure.
{ find "$root" -xdev -type f -printf '%s\t%p\n' 2>"$errs" || true; } |
LC_ALL=C SV_ROOT="$root" awk -v D="$depth" -v TOP="$top" -v MINP="$minp" '
function tenth(v,    t) {
    t = int(v * 10 + 0.5)
    return sprintf("%d.%d", int(t / 10), t % 10)
}
function human(b,    v, n, u, i) {
    if (b < 1024) return sprintf("%d B", b)
    n = split("KB MB GB TB PB", u, " ")
    v = b
    for (i = 1; i <= n; i++) {
        v /= 1024
        if (v < 1024) break
    }
    if (i > n) i = n
    return tenth(v) " " u[i]
}
function pct(s) { return total > 0 ? s * 100 / total : 0 }
function lead(s) { return sprintf("%5s%%  %9s", tenth(pct(s)), human(s)) }
function folderrow(s, text, level,    fill, bar, i) {
    fill = int(pct(s) / 5 + 0.5)
    bar = ""
    for (i = 1; i <= 20; i++) bar = bar (i <= fill ? "#" : ".")
    printf "%s  [%s]  %*s%s\n", lead(s), bar, level * 2, "", text
}
# Register key as a child of parent the first time it is seen.
function touch(key, parent, text) {
    if (key in size) return
    size[key] = 0
    label[key] = text
    child[parent, ++nchild[parent]] = key
}
function bigger(a, b) {
    if (size[a] != size[b]) return size[a] > size[b]
    return (label[a] "") < (label[b] "")
}
function render(key, level,    n, i, c, best, found, shown, rest, rsize) {
    folderrow(size[key], label[key], level)
    n = nchild[key]
    shown = 0
    while (shown < TOP) {
        found = 0
        for (i = 1; i <= n; i++) {
            c = child[key, i]
            if (c in used) continue
            if (!found || bigger(c, best)) { best = c; found = 1 }
        }
        if (!found || pct(size[best]) < MINP) break
        used[best] = 1
        shown++
        render(best, level + 1)
    }
    rest = 0
    rsize = 0
    for (i = 1; i <= n; i++) {
        c = child[key, i]
        if (c in used) continue
        rest++
        rsize += size[c]
    }
    if (rest > 0)
        folderrow(rsize, "(" rest " smaller " (rest == 1 ? "item" : "items") ")", level + 1)
}
BEGIN {
    ROOT = ENVIRON["SV_ROOT"]
    prefixlen = length(ROOT ~ /\/$/ ? ROOT : ROOT "/")
    size[""] = 0
    label[""] = ROOT
    nchild[""] = 0
    nbig = 0
}
{
    tab = index($0, "\t")
    if (tab < 2) next
    sz = substr($0, 1, tab - 1)
    if (sz !~ /^[0-9]+$/) next
    sz += 0
    rel = substr($0, tab + prefixlen + 1)
    n = split(rel, part, "/")
    dirs = n - 1

    if (++files % 250000 == 0)
        printf "... %d files scanned\n", files > "/dev/stderr"

    # Add the file to each folder above it, down to depth D.
    key = ""
    size[key] += sz
    for (i = 1; i <= dirs && i <= D; i++) {
        sub_key = (key == "" ? part[i] : key "/" part[i])
        touch(sub_key, key, part[i])
        size[sub_key] += sz
        key = sub_key
    }
    # Files sitting directly in a folder that gets expanded
    # show up as one "(files here)" row among its children.
    if (dirs < D) {
        own = key "/\001"
        touch(own, key, "(files here)")
        size[own] += sz
    }

    name = part[n]
    ext = "(none)"
    if (match(name, /\.[^.]+$/) && RSTART > 1) ext = tolower(substr(name, RSTART))
    extsize[ext] += sz
    extfiles[ext]++

    # Keep the TOP largest files; bigmin is the smallest kept.
    if (nbig < TOP) { at = ++nbig }
    else if (sz > bigmin) { at = bigminat }
    else next
    bigsize[at] = sz
    bigpath[at] = rel
    if (nbig == TOP) {
        bigmin = bigsize[1]
        bigminat = 1
        for (i = 2; i <= TOP; i++)
            if (bigsize[i] < bigmin) { bigmin = bigsize[i]; bigminat = i }
    }
}
END {
    total = size[""]
    print "Storage view: " ROOT
    printf "Total: %s in %d files\n", human(total), files
    print ""
    printf "Folders (depth %d, top %d per folder, share of total)\n", D, TOP
    render("", 0)

    print ""
    print "Largest files"
    for (shown = 0; shown < nbig; shown++) {
        best = 0
        for (i = 1; i <= nbig; i++) {
            if (i in bigdone) continue
            if (!best || bigsize[i] > bigsize[best] ||
                (bigsize[i] == bigsize[best] && (bigpath[i] "") < (bigpath[best] "")))
                best = i
        }
        bigdone[best] = 1
        print lead(bigsize[best]) "  " bigpath[best]
    }

    print ""
    print "File types"
    for (shown = 0; shown < TOP; shown++) {
        found = 0
        for (e in extsize) {
            if (e in extdone) continue
            if (!found || extsize[e] > extsize[best] ||
                (extsize[e] == extsize[best] && (e "") < (best "")))
                { best = e; found = 1 }
        }
        if (!found) break
        extdone[best] = 1
        printf "%s  %s (%d %s)\n", lead(extsize[best]), best, extfiles[best],
            (extfiles[best] == 1 ? "file" : "files")
    }
}
' > "$report"

# A file name can hold control characters, which a terminal
# would obey. Show all but the line breaks as "?".
LC_ALL=C tr '\001-\011\013-\037\177' '?' < "$report"
skipped=$(wc -l < "$errs" | tr -d ' ')
if [ "$skipped" -gt 0 ]; then
    echo ""
    echo "Note: $skipped unreadable paths were skipped and are not counted."
fi
exit 0
