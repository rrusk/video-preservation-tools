#!/usr/bin/env bash
# ==============================================================================
# seed_mpg_chapters.sh — seed a first-draft chapter set on a DVD mpg from a
# DV file's already-finalized chapters.
#
# The DV is trimmed BEFORE chapters are marked (dv_trim.sh, then
# dv_annotate.sh), so a DV's chapters_raw.tsv is already on the DV's final
# timeline -- no rebasing is ever needed for it. The DVD mpg, however, is
# trimmed SEPARATELY and LATER, once you get around to actually processing
# that tape's DVD-derived content -- at that point its own timeline starts
# fresh from 0 at the trimmed mpg's first frame.
#
# "Second N on the DV" is not "second N on the trimmed mpg": they are two
# independent captures of the same tape, made on different equipment, with
# different leader lengths, and the offset between them drifts and steps
# along the recording. The pair's alignment (alignment.json: the offset
# measured at points along the tape) is what relates them, so each DV mark
# is moved by the offset at its own position -- never by one constant
# offset, which is right only where it was measured.
#
# The alignment used is, in order: --alignment FILE; the one kept beside
# either file (<stem>.annotations/alignment.json, found by
# lib/alignment_sidecar.py at the files' current sizes); a comparison
# session's (<root>/non-ai/compare_<a>_vs_<b>/alignment.json, saved by
# dv_annotate.sh or dual_compare.sh). With none, the DV's times are copied
# unchanged as a rough draft, and the run says so.
#
# The marks this writes are a draft either way: the alignment is an
# interpolation between its points, and a mark near a recording break, where
# the offset steps, can land seconds off. place_mpg_chapters.py then moves
# each mark onto the MPG's own pictures, and the audit and review tools
# mark the set REVIEWED. Every seed writes <stem>.annotations/
# chapter_seed_record.json -- which DV chapters, which alignment, which
# stretch of the DV the MPG covers -- marked UNREVIEWED, which those tools
# read and the DVD batch requires to be REVIEWED.
#
# The DV's own chapters are never modified.
# ==============================================================================
{
main() {
set -euo pipefail

VERSION="1.0.0"

die() { printf '[ERROR] %s\n' "$*" >&2; exit 1; }

usage() {
    cat <<'EOF'
Usage:
  seed_mpg_chapters.sh [OPTIONS] DV_MEDIA MPG_MEDIA

Description:
  Start an MPG's chapter set from a DV capture's chapters of the same tape:
  the same titles, each moved onto the MPG's timeline by the pair's alignment
  at its own position. Marks that fall outside the MPG (a DVD holding part of
  the tape) are left out, and the record says which stretch of the DV the
  MPG covers. Without an alignment the DV's times are copied unchanged, as a
  rough draft. Either way the set is a draft, recorded UNREVIEWED in
  MPG.annotations/chapter_seed_record.json, for place_mpg_chapters.py to
  place on the MPG's pictures and the audit and review tools to confirm.

  The alignment is the one named with --alignment, else the one kept beside
  either file (<stem>.annotations/alignment.json), else a comparison
  session's from dv_annotate.sh or dual_compare.sh
  ($VIDEO_PRESERVATION_ROOT/non-ai/compare_<a>_vs_<b>/alignment.json).

Arguments:
  DV_MEDIA             DV media path, annotations directory, or bare stem.
  MPG_MEDIA            Trimmed MPG path, annotations directory, or bare stem.

Optional dependency:
  ffprobe              Reads the MPG's duration and frame rate, to leave out
                       marks beyond its end and check the draft against it.
                       Without it the seed is still written and the run says
                       what was not checked.

Options:
      --alignment FILE The pair's alignment.json, when it is not found beside
                       either file or in a comparison session.
      --dv-dir DIR     Resolve a bare DV stem in DIR.
      --mpg-dir DIR    Resolve a bare MPG stem in DIR.
      --dry-run        Show what would be seeded without writing files.
      --force          Replace an existing MPG chapter set.
  -h, --help           Show this help and exit.
  -V, --version        Show the version and exit.

Examples:
  seed_mpg_chapters.sh capture.dv transfer.mpg
  seed_mpg_chapters.sh --alignment session/alignment.json capture.dv transfer.mpg
  seed_mpg_chapters.sh --dry-run capture.dv transfer.mpg

Dependencies:
  python3
EOF
}

usage_error() {
    printf '[ERROR] %s\n' "$*" >&2
    printf "Try '%s --help' for more information.\n" "${0##*/}" >&2
    exit 2
}

# ------------------------------------------------------------------------------
# Resolve <media_dir>/<stem>.annotations/ for one media argument.  Mirrors
# the same three-way resolution chapters.sh text-edit and apply use, but
# as a function since this script needs to do it twice (DV source, mpg
# target). Echoes the resolved annotations directory on success.
# ------------------------------------------------------------------------------
resolve_annotations_dir() {
    local input="$1" dir_override="$2" label="$3"
    local annotations_dir media_dir media_base media_stem

    if [[ -d "$input" && "$input" == *.annotations ]]; then
        annotations_dir="${input%/}"
        media_stem=$(basename -- "$annotations_dir")
        media_stem="${media_stem%.annotations}"
    elif [[ -f "$input" ]]; then
        media_dir=$(dirname -- "$input")
        media_base=$(basename -- "$input")
        media_stem="${media_base%.*}"
        annotations_dir="${media_dir}/${media_stem}.annotations"
    else
        media_base=$(basename -- "$input")
        media_stem="${media_base%.*}"
        [[ -n "$media_stem" ]] || die "could not determine a ${label} stem from: $input"
        [[ -n "$dir_override" ]] || die "'$input' is not an existing file or .annotations dir -- pass --${label}-dir DIR"
        annotations_dir="${dir_override%/}/${media_stem}.annotations"
    fi
    printf '%s\n' "$annotations_dir"
}

# Find the media itself, by the same three rules resolve_annotations_dir
# uses, trying EXTENSIONS in turn. The duration check and the alignment need
# the media, not the sidecar, and the two are reached differently: a bare
# stem resolves through its --*-dir option, and an annotations directory has
# its media beside it. Printing nothing means there is no media to use, which
# is a different answer from "ffprobe is missing".
resolve_media_file() {
    local input="$1" dir_override="$2" extensions="$3"
    local search_dir media_stem candidate extension
    local -a matches=()

    if [[ -f "$input" ]]; then
        printf '%s\n' "$input"
        return 0
    fi
    if [[ -d "$input" && "$input" == *.annotations ]]; then
        search_dir=$(dirname -- "${input%/}")
        media_stem=$(basename -- "${input%/}")
        media_stem="${media_stem%.annotations}"
    else
        [[ -n "$dir_override" ]] || return 0
        search_dir="${dir_override%/}"
        media_stem=$(basename -- "$input")
        media_stem="${media_stem%.*}"
    fi
    [[ -n "$media_stem" && -d "$search_dir" ]] || return 0

    for extension in $extensions; do
        candidate="${search_dir}/${media_stem}.${extension}"
        [[ -f "$candidate" ]] && matches+=("$candidate")
    done
    # Only a unique match is used: two containers of the same stem could have
    # different durations, and guessing between them would make the warning
    # less trustworthy than no warning at all.
    (( ${#matches[@]} == 1 )) && printf '%s\n' "${matches[0]}"
    return 0
}

# ------------------------------------------------------------------------------
# Arguments.
# ------------------------------------------------------------------------------
DV_DIR_OVERRIDE=""
MPG_DIR_OVERRIDE=""
ALIGNMENT=""
FORCE=0
DRY_RUN=0
POSITIONAL=()

while [[ $# -gt 0 ]]; do
    case "$1" in
        --alignment)   (( $# >= 2 )) || usage_error "--alignment requires a file"; ALIGNMENT="$2"; shift 2 ;;
        --alignment=*) ALIGNMENT="${1#*=}"; shift ;;
        --dv-dir)    (( $# >= 2 )) || usage_error "--dv-dir requires a directory"; DV_DIR_OVERRIDE="$2"; shift 2 ;;
        --dv-dir=*)  DV_DIR_OVERRIDE="${1#*=}"; shift ;;
        --mpg-dir)   (( $# >= 2 )) || usage_error "--mpg-dir requires a directory"; MPG_DIR_OVERRIDE="$2"; shift 2 ;;
        --mpg-dir=*) MPG_DIR_OVERRIDE="${1#*=}"; shift ;;
        --dry-run)   DRY_RUN=1; shift ;;
        --force)     FORCE=1; shift ;;
        -V|--version) printf '%s %s\n' "${0##*/}" "$VERSION"; exit 0 ;;
        -h|--help)   usage; exit 0 ;;
        --)          shift; POSITIONAL+=("$@"); break ;;
        -*)          usage_error "unknown option: $1" ;;
        *)           POSITIONAL+=("$1"); shift ;;
    esac
done

(( ${#POSITIONAL[@]} == 2 )) || usage_error "exactly two media arguments are required"
DV_INPUT="${POSITIONAL[0]}"
MPG_INPUT="${POSITIONAL[1]}"
command -v python3 >/dev/null 2>&1 || die "python3 not found"
[[ -z "$ALIGNMENT" || -f "$ALIGNMENT" ]] || die "alignment not found: $ALIGNMENT"

# ------------------------------------------------------------------------------
# Resolve both sides.
# ------------------------------------------------------------------------------
DV_ANNOTATIONS_DIR=$(resolve_annotations_dir "$DV_INPUT" "$DV_DIR_OVERRIDE" "dv")
MPG_ANNOTATIONS_DIR=$(resolve_annotations_dir "$MPG_INPUT" "$MPG_DIR_OVERRIDE" "mpg")

DV_CHAPTERS_RAW="${DV_ANNOTATIONS_DIR}/chapters_raw.tsv"
[[ -f "$DV_CHAPTERS_RAW" ]] || die "no chapters_raw.tsv in $DV_ANNOTATIONS_DIR (nothing to seed from)"

MPG_CHAPTERS_RAW="${MPG_ANNOTATIONS_DIR}/chapters_raw.tsv"
MPG_CHAPTERS_TXT="${MPG_ANNOTATIONS_DIR}/chapters.txt"
MPG_SEED_RECORD="${MPG_ANNOTATIONS_DIR}/chapter_seed_record.json"

if [[ ( -f "$MPG_CHAPTERS_RAW" || -f "$MPG_CHAPTERS_TXT" || -f "$MPG_SEED_RECORD" ) \
        && "$FORCE" -ne 1 ]]; then
    if [[ "$DRY_RUN" -eq 1 ]]; then
        printf '[WARNING] An MPG chapter set already exists; a real run would require --force: %s\n' \
            "$MPG_ANNOTATIONS_DIR" >&2
    else
        die "an MPG chapter file already exists in $MPG_ANNOTATIONS_DIR -- pass --force to overwrite" \
            "(this refusal exists so a chapter set you've already started" \
            "refining on the mpg is never silently clobbered by re-seeding)"
    fi
fi

MPG_MEDIA_FILE=$(resolve_media_file "$MPG_INPUT" "$MPG_DIR_OVERRIDE" "mpg mpeg vob m2v ts mkv mp4")
DV_MEDIA_FILE=$(resolve_media_file "$DV_INPUT" "$DV_DIR_OVERRIDE" "dv avi")
LIB_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)/lib"
COMPARE_DIR="${VIDEO_PRESERVATION_ROOT:-$HOME/VideoPreservation}/non-ai"

printf '[INFO] DV chapters source  : %s\n' "$DV_CHAPTERS_RAW"
printf '[INFO] MPG chapters target : %s\n' "$MPG_CHAPTERS_RAW"
printf '[INFO] MPG OGM target      : %s\n' "$MPG_CHAPTERS_TXT"

[[ "$DRY_RUN" -eq 1 ]] || mkdir -p "$MPG_ANNOTATIONS_DIR"

# ------------------------------------------------------------------------------
# Seed. Each DV mark is moved onto the MPG's timeline by the alignment's
# offset at its own position -- the points' offsets interpolated along the DV
# timeline and held flat beyond the first and last, as judge_dropouts.py
# maps a DV time -- or copied unchanged when there is no alignment. Marks
# before the MPG's start or beyond its end belong to another transfer and are
# left out; of those kept, the first starts the MPG when it is the chapter
# under way there or the DV's own first chapter at the DV's start
# (place_mpg_chapters.py places both the same way). The chapter times are
# written in whole milliseconds, so a seconds field never reads 60. The
# stretch of the DV the MPG covers is recorded as dv_span_secs, the range
# place_mpg_chapters.py and audit_translated_chapter_cuts.py pair the marks
# over. chapters.txt is regenerated the same way chapters.sh and
# dv_annotate.sh write it. The last line printed names the mode for the
# messages below: "aligned" or "copied".
# ------------------------------------------------------------------------------
SEED_OUTPUT=$(python3 - "$DV_CHAPTERS_RAW" "$MPG_CHAPTERS_RAW" "$MPG_CHAPTERS_TXT" \
    "$MPG_SEED_RECORD" "$MPG_MEDIA_FILE" "$DV_MEDIA_FILE" "$ALIGNMENT" "$LIB_DIR" \
    "$COMPARE_DIR" "$DRY_RUN" "${0##*/} $VERSION" "$MPG_ANNOTATIONS_DIR" "$DV_ANNOTATIONS_DIR" << 'PYEOF'
import datetime, json, os, stat, subprocess, sys, tempfile

(dv_raw, mpg_raw, mpg_txt, record_path, mpg_media, dv_media, named_alignment, lib_dir,
 compare_dir, dry_run, seeded_by, mpg_annotations, dv_annotations) = sys.argv[1:]
dry_run = dry_run == "1"
sys.path.insert(0, lib_dir)
import alignment_sidecar                                     # noqa: E402

def stem_of(annotations):
    return os.path.basename(os.path.normpath(annotations))[:-len(".annotations")]

mpg_stem, dv_stem = stem_of(mpg_annotations), stem_of(dv_annotations)

marks = []
with open(dv_raw, encoding="utf-8") as f:
    next(f, None)  # header
    for line in f:
        parts = line.rstrip("\n").split("\t")
        if len(parts) < 3:
            continue
        marks.append((float(parts[0]), parts[1], parts[2]))
marks.sort(key=lambda r: r[0])


def probe(media):
    """(duration, frames a second) of the MPG; None and NTSC when unknown."""
    rate = 30000 / 1001
    if not media:
        return None, rate
    try:
        out = subprocess.run(["ffprobe", "-v", "error", "-select_streams", "v:0",
                              "-show_entries", "stream=r_frame_rate:format=duration",
                              "-of", "json", media], capture_output=True, text=True, check=True).stdout
        info = json.loads(out)
        num, _, den = str(info["streams"][0]["r_frame_rate"]).partition("/")
        if float(den or 1) > 0 and float(num) > 0:
            rate = float(num) / float(den or 1)
        return float(info["format"]["duration"]), rate
    except (OSError, subprocess.CalledProcessError, ValueError, KeyError, IndexError):
        return None, rate


def named(recorded, media, stem):
    """2 when the alignment names this file by path, 1 by name, 0 not at all."""
    if not isinstance(recorded, str) or not recorded:
        return 0
    if media and os.path.realpath(recorded) == os.path.realpath(media):
        return 2
    base = os.path.basename(recorded)
    if media:
        return 1 if base == os.path.basename(media) else 0
    return 1 if os.path.splitext(base)[0] == stem else 0


def orientation(data):
    """(MPG is the left file, "") or (None, why the alignment is not of these files)."""
    if not isinstance(data, dict):
        return None, "it is not an alignment record"
    best = None
    for mpg_key, dv_key in (("left_file", "right_file"), ("right_file", "left_file")):
        score = (named(data.get(mpg_key), mpg_media, mpg_stem), named(data.get(dv_key), dv_media, dv_stem))
        if all(score) and (best is None or sum(score) > best[0]):
            best = (sum(score), mpg_key, dv_key)
    if best is None:
        return None, (f"it names {os.path.basename(str(data.get('left_file', '?')))} and "
                      f"{os.path.basename(str(data.get('right_file', '?')))}, not these two files")
    for key, media in ((best[1], mpg_media), (best[2], dv_media)):
        size = data.get(key + "_size")
        if media and size not in (None, ""):
            try:
                if int(str(size)) != os.path.getsize(media):
                    return None, (f"it was measured on another version of {os.path.basename(media)} "
                                  f"(trimmed or rebuilt since)")
            except (TypeError, ValueError, OSError):
                pass
    return best[1] == "left_file", ""


def candidates():
    if named_alignment:
        yield named_alignment, "named with --alignment", True
        return
    if mpg_media and dv_media:
        found = alignment_sidecar.find(mpg_media, dv_media)
        if found:
            yield found[0], "kept beside the media", False
    for a, b in ((mpg_stem, dv_stem), (dv_stem, mpg_stem)):
        session = os.path.join(compare_dir, f"compare_{a}_vs_{b}", "alignment.json")
        if os.path.isfile(session):
            yield session, "a comparison session's", False


alignment = data = mpg_left = None
how = ""
for path, how, required in candidates():
    try:
        with open(path, encoding="utf-8") as fh:
            loaded = json.load(fh)
    except (OSError, ValueError) as exc:
        mpg_left, why = None, f"it could not be read ({exc})"
    else:
        mpg_left, why = orientation(loaded)
    if mpg_left is None:
        if required:
            sys.exit(f"[ERROR] {path} cannot be used: {why}")
        print(f"[WARNING] {path} not used: {why}", file=sys.stderr)
        continue
    alignment, data = os.path.abspath(path), loaded
    break

duration, fps = probe(mpg_media)
frame = 1.0 / fps


def hms(secs):
    whole = int(round(secs * 1000))
    return "%02d:%02d:%02d.%03d" % (whole // 3600000, whole // 60000 % 60, whole // 1000 % 60, whole % 1000)


record = {"seeded_at": datetime.datetime.now().astimezone().isoformat(timespec="seconds"),
          "seeded_by": seeded_by,
          "dv_chapters_source": os.path.abspath(dv_raw),
          "dv_media": os.path.abspath(dv_media) if dv_media else "",
          "mpg_file": os.path.abspath(mpg_media) if mpg_media else ""}

if alignment is None:
    print("[INFO] Alignment           : none found beside either file or in a comparison session;")
    print("                              the DV's times are copied unchanged")
    rows = [("%.3f" % secs, tc, title) for secs, tc, title in marks]
    times = [secs for secs, _, _ in marks]
    record.update(alignment_file="", alignment_points=[],
                  translation="DV times copied unchanged (no alignment)")
    mode = "copied"
else:
    print(f"[INFO] Alignment           : {alignment} ({how})")
    points = []
    for p in data.get("offset_points") or []:
        try:
            secs, off = float(p["secs"]), float(p["offset"])
        except (KeyError, TypeError, ValueError):
            continue
        points.append((secs - off if mpg_left else secs, off))   # on the DV timeline
    points.sort()
    scalar = float(data.get("offset") or 0)

    def offset_at(t):
        if not points:
            return scalar
        if len(points) == 1 or t <= points[0][0]:
            return points[0][1]
        if t >= points[-1][0]:
            return points[-1][1]
        for (s0, o0), (s1, o1) in zip(points, points[1:]):
            if s0 <= t <= s1:
                return o0 if s1 == s0 else o0 + (t - s0) / (s1 - s0) * (o1 - o0)
        return points[-1][1]

    def to_mpg(t):
        return t + offset_at(t) if mpg_left else t - offset_at(t)

    mapped = [to_mpg(secs) for secs, _, _ in marks]
    inside = [n for n, t in enumerate(mapped) if t >= 0 and (duration is None or t < duration)]
    # The chapter under way when the MPG begins: the last mark before its
    # start, ahead of the first mark inside it -- or of none, when the MPG lies
    # wholly within one chapter. A mark already at the MPG's start leaves
    # nothing under way.
    ahead_of = inside[0] if inside else len(marks)
    before = [n for n in range(ahead_of) if mapped[n] < 0]
    under_way = before[-1] if before and not (inside and mapped[inside[0]] <= 1.5 * frame) else None
    if not inside and under_way is None:
        sys.exit(f"[ERROR] none of the DV's {len(marks)} chapter(s) falls within the MPG through {alignment}")
    first = inside[0] if under_way is None else under_way
    last = inside[-1] if inside else under_way
    kept = list(range(first, last + 1))
    times = []
    for n in kept:
        t = mapped[n]
        # The first mark kept starts the MPG when it is the chapter under way
        # there, or the DV's own first chapter at the DV's start, wherever the
        # translation of that second landed (place_mpg_chapters.py places it
        # the same way). Coverage is decided first, so a DV start the MPG does
        # not reach is left out rather than moved onto it.
        if n == first and (t < 0 or (n == 0 and marks[0][0] <= 1.5 * frame)):
            t = 0.0
        elif t < 0 or (duration is not None and t >= duration):
            limit = 0.0 if t < 0 else duration - frame
            print(f"[WARNING] {marks[n][2]!r} lands outside the MPG through the alignment "
                  f"({hms(t)}); seeded at {hms(limit)} for placement or review to settle", file=sys.stderr)
            t = limit
        times.append(t)
    for a, b in zip(times, times[1:]):
        if b <= a:
            print(f"[WARNING] two marks cross at {hms(b)}: the alignment steps between them there; "
                  f"placement or review settles them", file=sys.stderr)
            break
    if duration is None:
        print("[WARNING] The MPG's duration could not be read; marks beyond its end were not "
              "left out.", file=sys.stderr)
    if len(kept) < len(marks):
        start = marks[first][0]
        end = marks[last + 1][0] if last + 1 < len(marks) else marks[last][0] + 0.001
        # The readers pair the DV marks in this span with the MPG's, in order.
        if [n for n, (secs, _, _) in enumerate(marks) if start - 0.050 <= secs < end] != kept:
            sys.exit("[ERROR] the DV marks the MPG covers cannot be told apart from their "
                     "neighbours (two chapters within 50 ms)")
        record["dv_span_secs"] = [round(start, 6), round(end, 6)]
        print(f"[INFO] DV span             : {hms(start)} to {hms(end)}; "
              f"{len(marks) - len(kept)} chapter(s) outside the MPG left out")
    rows = [("%.6f" % t, hms(t), marks[n][2]) for n, t in zip(kept, times)]
    record.update(alignment_file=alignment, alignment_points=data.get("offset_points") or [],
                  translation="offset at each DV mark, interpolated between the alignment's points "
                              "on the DV timeline and held flat beyond them; a first chapter at the "
                              "DV's start, or the one under way when the MPG begins, at the MPG's start")
    mode = "aligned"

record.update(chapter_count=len(rows), review_status="UNREVIEWED")

if dry_run:
    print(f"Would seed {len(rows)} chapter(s).")
    print(mode)
    sys.exit(0)


def sibling_temp(target):
    directory = os.path.dirname(os.path.abspath(target))
    fd, path = tempfile.mkstemp(prefix=".seed_chapters.", dir=directory, text=True)
    os.close(fd)
    if os.path.exists(target):
        mode_bits = stat.S_IMODE(os.stat(target).st_mode)
    else:
        mask = os.umask(0)
        os.umask(mask)
        mode_bits = 0o666 & ~mask
    os.chmod(path, mode_bits)
    return path


raw_lines = ["dv_secs\ttc\ttitle\n"] + ["%s\t%s\t%s\n" % row for row in rows]
txt_lines = []
for i, ((_, _, title), secs) in enumerate(zip(rows, times), 1):
    txt_lines += ["CHAPTER%02d=%s\n" % (i, hms(secs)), "CHAPTER%02dNAME=%s\n" % (i, title)]
outputs = [(mpg_raw, "".join(raw_lines)), (mpg_txt, "".join(txt_lines)),
           (record_path, json.dumps(record, indent=2) + "\n")]
temps = []
try:
    for target, text in outputs:
        temps.append(sibling_temp(target))
        with open(temps[-1], "w", encoding="utf-8") as f:
            f.write(text)
    for (target, _), temp in zip(outputs, temps):
        os.replace(temp, target)
    temps = []
finally:
    for path in temps:
        try:
            os.unlink(path)
        except FileNotFoundError:
            pass

print("Seeded %d chapter(s)." % len(rows))
print(mode)
PYEOF
) || exit 1
SEED_MODE=${SEED_OUTPUT##*$'\n'}
printf '%s\n' "${SEED_OUTPUT%$'\n'*}"

if [[ "$DRY_RUN" -eq 1 ]]; then
    printf '[INFO] Dry run; no files were written.\n'
    exit 0
fi

# ------------------------------------------------------------------------------
# Duration check.
#
# Seeded times come from the DV, so marks can land past the end of a shorter
# trimmed MPG. That is legitimate here -- these are placeholders awaiting
# retiming, and refusing them would throw away the titles and their order,
# which is the only thing this tool is claiming to provide. Staying silent is
# not: a mark beyond the end cannot be reached in the viewer and cannot be
# applied to a finished derivative, so it would be discovered later, by hand.
# Warn, name the first one, and continue.
# ------------------------------------------------------------------------------
if [[ -z "$MPG_MEDIA_FILE" ]]; then
    printf '\n[WARNING] The MPG media could not be resolved from %s;\n' "$MPG_INPUT" >&2
    printf '          duration validation was not performed.\n' >&2
elif ! command -v ffprobe >/dev/null 2>&1; then
    printf '\n[WARNING] ffprobe is not installed; duration validation was not\n' >&2
    printf '          performed against %s.\n' "$MPG_MEDIA_FILE" >&2
else
    MPG_DURATION=$(ffprobe -v error -show_entries format=duration \
        -of default=noprint_wrappers=1:nokey=1 "$MPG_MEDIA_FILE" 2>/dev/null || true)
    if [[ "$MPG_DURATION" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
        BEYOND=$(awk -F '\t' -v dur="$MPG_DURATION" '
            NR > 1 && NF >= 3 && ($1 + 0) > dur {
                count++
                if (first_tc == "") { first_tc = $2; first_title = $3 }
            }
            END { printf "%d\t%s\t%s", count + 0, first_tc, first_title }
        ' "$MPG_CHAPTERS_RAW")
        IFS=$'\t' read -r BEYOND_COUNT FIRST_TC FIRST_TITLE <<<"$BEYOND"
        if (( BEYOND_COUNT > 0 )); then
            printf '\n[WARNING] %d seeded mark(s) fall beyond the MPG duration of %.3fs.\n' \
                "$BEYOND_COUNT" "$MPG_DURATION" >&2
            printf '          First: %s  %s\n' "$FIRST_TC" "$FIRST_TITLE" >&2
            printf '          They cannot be reached in the viewer or applied to a\n' >&2
            printf '          derivative until they are retimed. The draft was still\n' >&2
            printf '          written, unreviewed, because the titles and their order\n' >&2
            printf '          are what this tool provides.\n' >&2
        fi
    else
        printf '\n[WARNING] Could not read the duration of %s; seeded marks were\n' \
            "$MPG_MEDIA_FILE" >&2
        printf '          not checked against it.\n' >&2
    fi
fi

MPG_SHOWN="${MPG_MEDIA_FILE:-<path to the mpg file>}"
MPG_FOLDER=$(dirname -- "$MPG_ANNOTATIONS_DIR")
echo ""
if [[ "$SEED_MODE" == aligned ]]; then
    echo "Seeded (UNREVIEWED -- each DV mark moved through the alignment; a draft for"
    echo "placement on the MPG's own pictures, then review):"
else
    echo "Seeded (UNREVIEWED -- timing is copied as-is from the DV and is only a"
    echo "starting point, not a claim of accuracy on the mpg's own timeline):"
fi
echo "  $MPG_CHAPTERS_RAW"
echo "  $MPG_CHAPTERS_TXT"
echo "  $MPG_SEED_RECORD"
echo ""
echo "Next steps:"
if [[ "$SEED_MODE" == aligned ]]; then
    echo "  place_mpg_chapters.py ${MPG_SHOWN}           # where each mark goes on the MPG's cuts"
    echo "  place_mpg_chapters.py ${MPG_SHOWN} --apply"
else
    echo "  chapters.sh viewer-edit ${MPG_SHOWN}   # watch the mpg, move each mark where it belongs (m)"
fi
echo "  audit_translated_chapter_cuts.py ${MPG_FOLDER} --json ${MPG_FOLDER}/chapter_audit.json \\"
echo "      --manual-tsv ${MPG_FOLDER}/chapter_review.tsv"
echo "  review_translated_chapter_cuts.py ${MPG_FOLDER}/chapter_review.tsv   # confirm what the audit flags"
echo "The review marks the set REVIEWED, which batch_denoise_dvd_mpg.sh requires."
}

# Run main only when executed, not when sourced, so tests can load the
# functions above without invoking the tool.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
