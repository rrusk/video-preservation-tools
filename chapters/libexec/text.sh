#!/usr/bin/env bash
# ==============================================================================
# chapters.sh text-edit — rename, retime, or delete chapters for a DV or mpg's
# chapter set, consistently across the two files that represent a chapter.
#
# A chapter lives beside its source media file, in:
#   <media_dir>/<stem>.annotations/chapters_raw.tsv   (dv_secs / tc / title)
#                                                       <- SOURCE OF TRUTH
#   <media_dir>/<stem>.annotations/chapters.txt       (mkvmerge OGM,
#                                                       derived from the raw file)
#
# This is the same ".annotations" convention dv_trim.sh uses for
# trim_record.json and dv_annotate.sh uses for its own chapters_raw.tsv /
# chapters.txt / glitches.tsv -- there is exactly one copy of each file, no
# mirroring, and no separate session directory involved. The same convention
# works for either timeline this pipeline cares about:
#   - a DV file's own chapters (written live by dv_annotate.sh)
#   - an extracted/trimmed DVD mpg's chapters (seeded by seed_mpg_chapters.sh
#     from the DV's chapters, then refined here)
#
# chapters.txt is *regenerated* from chapters_raw.tsv (re-sorted and
# renumbered), so hand-editing chapters.txt is unsafe -- the next change
# overwrites it. This tool edits only chapters_raw.tsv, then regenerates
# chapters.txt, using the same OGM writer dv_annotate.sh uses, so the two
# never diverge. Run it when NOT playing (dv_annotate.sh's live tool
# appends; this tool rewrites).
#
# Best practices: minimal external deps (bash, python3, zenity), atomic
# writes, confirm-before-delete, current title pre-filled on rename.
# ==============================================================================
{
main() {
set -euo pipefail

VERSION="1.0.0"

DIALOG="zenity"

# Real newline for zenity --text arguments. Bash double-quoted strings don't
# interpret \n as a newline (it stays two literal characters), and relying
# on zenity's own text-preprocessing to convert that literal sequence into
# a line break is confirmed broken once --no-markup is used (the sequence
# then displays literally instead of breaking the line) -- an embedded real
# newline byte renders correctly regardless of markup mode.
NL=$'\n'

die() { printf '[ERROR] %s\n' "$*" >&2; exit 1; }
usage_error() {
    printf '[ERROR] %s\n' "$*" >&2
    printf "Try '%s --help' for more information.\n" "${0##*/}" >&2
    exit 2
}
info_popup() { "$DIALOG" --info --title="chapters" --text="$1" 2>/dev/null || true; }
err_popup()  { "$DIALOG" --error --title="chapters" --text="$1" 2>/dev/null || true; }

# zenity's --question/--error/--warning/--info support --no-markup, but
# --list (used for the action picker below) does not, per zenity's own
# per-dialog option groups. XML-escaping "&" as "&amp;" was tried first on
# the assumption --list also parsed Pango markup, but confirmed directly
# NOT to (zenity --help-list on the actual installed binary shows no such
# flag, and in practice the escape sequence itself displays literally
# instead of being converted back to "&"). Simplest fix that's correct
# regardless of whether any given dialog parses markup: don't escape it,
# just substitute the character. Display-only -- this never touches the
# actual stored title in chapters_raw.tsv.
sanitize_for_display() {
    local s="$1"
    # Always pad with spaces: "&" is often used with no surrounding spaces
    # (e.g. "R&D"), where a bare substitution would produce "RandD". Padding
    # unconditionally means titles that already had spaces around "&" get
    # doubled spaces, so collapse those afterward via tr -s, and trim in
    # case "&" was at the very start or end of the title.
    s="${s//&/ and }"
    s=$(printf '%s' "$s" | tr -s ' ')
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "$s"
}

usage() {
    cat <<'USAGE'
Usage:
  chapters.sh text-edit [OPTIONS] MEDIA

Description:
  Rename, retime, or delete chapters in MEDIA.annotations. MEDIA may be a
  media path, an annotations directory, or a bare stem resolved with --dir.

Arguments:
  MEDIA             Media path, .annotations directory, or bare media stem.

Options:
      --dir DIR     Resolve a bare media stem in DIR.
  -h, --help        Show this help and exit.
  -V, --version     Show the version and exit.

Examples:
  chapters.sh text-edit capture.dv
  chapters.sh text-edit capture.annotations
  chapters.sh text-edit --dir /archive/captures capture-name
USAGE
}

# ------------------------------------------------------------------------------
# Arguments.
# ------------------------------------------------------------------------------
DIR_OVERRIDE=""
INPUT=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --dir)    (( $# >= 2 )) || usage_error "--dir requires a directory"; DIR_OVERRIDE="$2"; shift 2 ;;
        --dir=*)  DIR_OVERRIDE="${1#*=}"; shift ;;
        -V|--version) printf '%s %s\n' "${0##*/}" "$VERSION"; exit 0 ;;
        -h|--help) usage; exit 0 ;;
        --)        shift; (( $# == 1 )) || usage_error "exactly one MEDIA argument is required"; [[ -z "$INPUT" ]] || usage_error "unexpected argument: $1"; INPUT="$1"; shift ;;
        -*)        usage_error "unknown option: $1" ;;
        *)
            [[ -z "$INPUT" ]] || usage_error "unexpected argument: $1"
            INPUT="$1"; shift
            ;;
    esac
done

[[ -n "$INPUT" ]] || usage_error "MEDIA is required"
command -v "$DIALOG" >/dev/null 2>&1 || die "zenity not found (sudo apt install zenity)"
command -v python3   >/dev/null 2>&1 || die "python3 not found"

# ------------------------------------------------------------------------------
# Resolve <media_dir>/<stem>.annotations/.
#
# Accepts, in order:
#   1. A path that already points at a "*.annotations" directory.
#   2. A path to an existing media file -- its own dir/stem are used.
#   3. A bare stem (file need not exist) -- requires --dir, since a stem
#      alone carries no directory information.
# ------------------------------------------------------------------------------
if [[ -d "$INPUT" && "$INPUT" == *.annotations ]]; then
    ANNOTATIONS_DIR="${INPUT%/}"
elif [[ -f "$INPUT" ]]; then
    MEDIA_DIR=$(dirname -- "$INPUT")
    MEDIA_BASE=$(basename -- "$INPUT")
    MEDIA_STEM="${MEDIA_BASE%.*}"
    ANNOTATIONS_DIR="${MEDIA_DIR}/${MEDIA_STEM}.annotations"
else
    # Bare stem (or a path that doesn't exist as either a file or an
    # .annotations dir) -- strip a trailing extension if one was given, and
    # require --dir to know where to look.
    MEDIA_BASE=$(basename -- "$INPUT")
    MEDIA_STEM="${MEDIA_BASE%.*}"
    [[ -n "$MEDIA_STEM" ]] || die "could not determine a media stem from: $INPUT"
    [[ -n "$DIR_OVERRIDE" ]] || die "'$INPUT' is not an existing file or .annotations dir -- pass --dir DIR"
    ANNOTATIONS_DIR="${DIR_OVERRIDE%/}/${MEDIA_STEM}.annotations"
fi

CHAPTERS_RAW="${ANNOTATIONS_DIR}/chapters_raw.tsv"
CHAPTERS_TXT="${ANNOTATIONS_DIR}/chapters.txt"

[[ -f "$CHAPTERS_RAW" ]] || die "no chapters_raw.tsv in $ANNOTATIONS_DIR (nothing to edit)"
echo "Annotations: $ANNOTATIONS_DIR"

# ------------------------------------------------------------------------------
# Regenerate chapters.txt from chapters_raw.tsv.  The OGM writer is
# byte-identical to the one in dv_annotate.sh so the two formats never
# diverge.
# ------------------------------------------------------------------------------
regen_chapters_txt() {
    python3 - "$CHAPTERS_RAW" "$CHAPTERS_TXT" <<'PY'
import sys
raw, out = sys.argv[1], sys.argv[2]
rows = []
with open(raw) as f:
    next(f, None)  # header
    for line in f:
        parts = line.rstrip("\n").split("\t")
        if len(parts) < 3:
            continue
        rows.append((float(parts[0]), parts[2]))
rows.sort(key=lambda r: r[0])
with open(out, "w") as f:
    for i, (secs, title) in enumerate(rows, 1):
        h = int(secs // 3600)
        m = int((secs % 3600) // 60)
        s = secs % 60
        f.write("CHAPTER%02d=%02d:%02d:%06.3f\n" % (i, h, m, s))
        f.write("CHAPTER%02dNAME=%s\n" % (i, title))
PY
}

# ------------------------------------------------------------------------------
# Chapter-table operations on chapters_raw.tsv (the source of truth).
# Rows are addressed by their 1-based index in time-sorted order, matching the
# numbering the user sees and the numbering in chapters.txt.  All rewrites are
# atomic (temp file + os.replace) and the raw file is rewritten time-sorted.
# ------------------------------------------------------------------------------

# Emit one line per chapter: "<idx>\t<tc>\t<title>" in time order (for the list).
list_chapters() {
    python3 - "$CHAPTERS_RAW" <<'PY'
import sys
rows = []
with open(sys.argv[1]) as f:
    next(f, None)
    for line in f:
        p = line.rstrip("\n").split("\t")
        if len(p) >= 3:
            rows.append((float(p[0]), p[1], p[2]))
rows.sort(key=lambda r: r[0])
for i, (_, tc, title) in enumerate(rows, 1):
    print("%d\t%s\t%s" % (i, tc, title))
PY
}

# Print the current title of chapter <idx> (1-based, time-sorted); empty if none.
title_of() {
    python3 - "$CHAPTERS_RAW" "$1" <<'PY'
import sys
idx = int(sys.argv[2])
rows = []
with open(sys.argv[1]) as f:
    next(f, None)
    for line in f:
        p = line.rstrip("\n").split("\t")
        if len(p) >= 3:
            rows.append((float(p[0]), p[1], p[2]))
rows.sort(key=lambda r: r[0])
if 1 <= idx <= len(rows):
    print(rows[idx - 1][2])
PY
}

# Print the current timecode (HH:MM:SS.mmm) of chapter <idx>; empty if none.
time_of() {
    python3 - "$CHAPTERS_RAW" "$1" <<'PY'
import sys
idx = int(sys.argv[2])
rows = []
with open(sys.argv[1]) as f:
    next(f, None)
    for line in f:
        p = line.rstrip("\n").split("\t")
        if len(p) >= 3:
            rows.append((float(p[0]), p[1], p[2]))
rows.sort(key=lambda r: r[0])
if 1 <= idx <= len(rows):
    print(rows[idx - 1][1])
PY
}

# Rename chapter <idx> to <newtitle> (passed via argv to avoid quoting issues).
rename_chapter() {
    python3 - "$CHAPTERS_RAW" "$1" "$2" <<'PY'
import sys, os
raw, idx, new_title = sys.argv[1], int(sys.argv[2]), sys.argv[3]
rows = []
with open(raw) as f:
    next(f, None)
    for line in f:
        p = line.rstrip("\n").split("\t")
        if len(p) >= 3:
            # Keep the original secs STRING, not just its float value --
            # rename never changes timing, so every row's stored precision
            # must survive unchanged (retime_chapter can legitimately
            # exceed 3 decimals; rewriting all rows through "%.3f" here
            # was silently truncating frame-accurate points on every
            # rename, even for chapters that weren't the one being renamed).
            rows.append([p[0], p[1], p[2]])
rows.sort(key=lambda r: float(r[0]))
if not (1 <= idx <= len(rows)):
    sys.exit("index out of range")
rows[idx - 1][2] = new_title
tmp = raw + ".tmp"
with open(tmp, "w") as f:
    f.write("dv_secs\ttc\ttitle\n")
    for secs, tc, title in rows:
        f.write("%s\t%s\t%s\n" % (secs, tc, title))
os.replace(tmp, raw)
PY
}

# Retime chapter <idx> to <newtime> (HH:MM:SS, MM:SS, or raw seconds; passed
# via argv to avoid quoting issues). Re-sorts afterward since a retime can
# move a chapter past its neighbors -- the row is identified by its CURRENT
# 1-based position before the move, same convention as rename/delete.
retime_chapter() {
    python3 - "$CHAPTERS_RAW" "$1" "$2" <<'PY'
import sys, os
raw, idx, new_time = sys.argv[1], int(sys.argv[2]), sys.argv[3]

def parse_time(s):
    s = s.strip()
    parts = s.split(":")
    try:
        if len(parts) == 3:
            h, m, sec = parts
            return int(h) * 3600 + int(m) * 60 + float(sec)
        elif len(parts) == 2:
            m, sec = parts
            return int(m) * 60 + float(sec)
        elif len(parts) == 1:
            return float(parts[0])
    except ValueError:
        pass
    sys.exit("could not parse time: %r (use HH:MM:SS, MM:SS, or seconds)" % s)

new_secs = parse_time(new_time)
if new_secs < 0:
    sys.exit("time cannot be negative: %r" % new_time)

rows = []
with open(raw) as f:
    next(f, None)
    for line in f:
        p = line.rstrip("\n").split("\t")
        if len(p) >= 3:
            # Keep the original secs STRING for every row -- only the
            # retimed row's secs is actually supposed to change.
            rows.append([p[0], p[1], p[2]])
rows.sort(key=lambda r: float(r[0]))
if not (1 <= idx <= len(rows)):
    sys.exit("index out of range")

h = int(new_secs // 3600); m = int((new_secs % 3600) // 60); s = new_secs % 60
new_tc = "%02d:%02d:%06.3f" % (h, m, s)
# %.6f, not %.3f: preserves whatever precision the user actually typed
# (e.g. seconds entered with more than 3 decimals) instead of immediately
# truncating a fresh, deliberately-precise retime to millisecond precision.
rows[idx - 1][0] = "%.6f" % new_secs
rows[idx - 1][1] = new_tc
rows.sort(key=lambda r: float(r[0]))   # re-sort: the retimed chapter may have moved

tmp = raw + ".tmp"
with open(tmp, "w") as f:
    f.write("dv_secs\ttc\ttitle\n")
    for secs, tc, title in rows:
        f.write("%s\t%s\t%s\n" % (secs, tc, title))
os.replace(tmp, raw)
PY
}

# Delete chapter <idx> (1-based, time-sorted).
delete_chapter() {
    python3 - "$CHAPTERS_RAW" "$1" <<'PY'
import sys, os
raw, idx = sys.argv[1], int(sys.argv[2])
rows = []
with open(raw) as f:
    next(f, None)
    for line in f:
        p = line.rstrip("\n").split("\t")
        if len(p) >= 3:
            # Keep the original secs STRING for the surviving rows --
            # deleting one chapter shouldn't truncate the others' precision.
            rows.append([p[0], p[1], p[2]])
rows.sort(key=lambda r: float(r[0]))
if not (1 <= idx <= len(rows)):
    sys.exit("index out of range")
del rows[idx - 1]
tmp = raw + ".tmp"
with open(tmp, "w") as f:
    f.write("dv_secs\ttc\ttitle\n")
    for secs, tc, title in rows:
        f.write("%s\t%s\t%s\n" % (secs, tc, title))
os.replace(tmp, raw)
PY
}

# ------------------------------------------------------------------------------
# Interactive loop.
# ------------------------------------------------------------------------------
while true; do
    # Build the zenity --list rows (flattened: idx, time, title, idx, time, ...).
    mapfile -t LINES < <(list_chapters)
    if [[ "${#LINES[@]}" -eq 0 ]]; then
        info_popup "No chapters in this annotations directory."
        break
    fi

    ROW_ARGS=()
    for ln in "${LINES[@]}"; do
        IFS=$'\t' read -r n tc title <<<"$ln"
        ROW_ARGS+=("$n" "$tc" "$title")
    done

    SEL=$("$DIALOG" --list \
        --title="Chapters — ${ANNOTATIONS_DIR##*/}" \
        --text="Select a chapter and click OK, then choose: Rename / Retime / Delete.${NL}Close this window to finish editing." \
        --width=720 --height=420 \
        --column="#" --column="Time" --column="Title" \
        --print-column=1 \
        "${ROW_ARGS[@]}" 2>/dev/null) || break   # Cancel/close -> done

    [[ -n "$SEL" ]] || break

    CUR_TITLE=$(title_of "$SEL")
    CUR_TITLE_DISPLAY=$(sanitize_for_display "$CUR_TITLE")

    ACTION=$("$DIALOG" --list --radiolist \
        --title="Chapter $SEL" \
        --text="Chapter $SEL: ${CUR_TITLE_DISPLAY}" \
        --width=420 --height=260 \
        --column="" --column="Action" \
        TRUE  "Rename" \
        FALSE "Retime" \
        FALSE "Delete" \
        FALSE "Cancel" 2>/dev/null) || continue

    case "$ACTION" in
        Rename)
            NEW=$("$DIALOG" --entry \
                --title="Rename chapter $SEL" \
                --text="New title for chapter $SEL:" \
                --entry-text="$CUR_TITLE" 2>/dev/null) || continue
            # Discard on blank/cancel (consistent with the marking UI).
            NEW_TRIMMED=$(printf '%s' "$NEW" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
            if [[ -z "$NEW_TRIMMED" ]]; then
                continue
            fi
            rename_chapter "$SEL" "$NEW_TRIMMED"
            regen_chapters_txt
            ;;
        Retime)
            CUR_TIME=$(time_of "$SEL")
            NEW_TIME=$("$DIALOG" --entry \
                --title="Retime chapter $SEL" \
                --text="New time for chapter $SEL (HH:MM:SS, MM:SS, or seconds):" \
                --entry-text="$CUR_TIME" 2>/dev/null) || continue
            NEW_TIME_TRIMMED=$(printf '%s' "$NEW_TIME" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
            if [[ -z "$NEW_TIME_TRIMMED" ]]; then
                continue
            fi
            if ! retime_chapter "$SEL" "$NEW_TIME_TRIMMED"; then
                err_popup "Could not retime chapter $SEL -- check the time format."
                continue
            fi
            regen_chapters_txt
            ;;
        Delete)
            if "$DIALOG" --question --no-markup \
                --title="Delete chapter $SEL" \
                --text="Delete chapter $SEL: \"${CUR_TITLE}\"?${NL}${NL}This cannot be undone." \
                2>/dev/null; then
                delete_chapter "$SEL"
                regen_chapters_txt
            fi
            ;;
        *)
            : # Cancel -> back to the list
            ;;
    esac
done

# ------------------------------------------------------------------------------
# Summary.
# ------------------------------------------------------------------------------
echo "Updated:"
echo "  $CHAPTERS_RAW"
echo "  $CHAPTERS_TXT"
}

# Run main only when executed, not when sourced, so tests can load the
# functions above without invoking the tool.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
