#!/usr/bin/env bash
# Compare a re-encode with the previous encode of the same source, one step at
# a time, expecting differences only around a repaired region.

{
usage() {
    cat <<'EOF'
Usage:
  compare_reencode.sh [OPTIONS] OLD NEW

Description:
  Compare a new encode against the previous encode of the same source in
  four steps, pausing for confirmation after each:

    1. encoder settings   x264 SEI string, stream fields, frame counts
    2. audio              every audio stream's compressed payload hash and
                          stream count, and each stream's start and end
                          relative to the video (a remux can shift audio
                          without changing a byte of it)
    3. frame identity     SHA-256 of every decoded frame (compare_frames.sh)
    4. picture PSNR       per-frame PSNR over the differing span, optionally
                          with a region cropped away

  Written for a re-encode made after a frame repair. Given identical settings
  x264 is deterministic, so frames outside the repair's zone of influence
  decode bit-identically. The zone spans from the encoder's lookahead before
  the repaired frame to the second IDR after it, widened by any temporal
  filters: rate control carries the repair's effect on picture complexity
  through the GOP that follows the repair's own. With --repair-time that
  window is checked explicitly: every differing frame must fall inside it.

  If step 1 finds the encoder settings differ, that premise is gone: every
  frame differs, and step 3 could only confirm it. Step 3 is then skipped
  and step 4 is offered over the whole file instead, defaulting to No,
  because PSNR can still show whether the pictures are equivalent outside
  the repair when the old settings cannot be reproduced -- but it cannot
  make the new encode the same encode. The result is FAIL either way.

Arguments:
  OLD                   The previous encode.
  NEW                   The new encode of the same source.

Options:
  --repair-time TIME    Position of the repair in the encodes (seconds, MM:SS,
                        or HH:MM:SS.mmm). Differences are expected only within
                        --window of the output frame at that time.
  --window BEFORE:AFTER Frames before and after the repair frame allowed to
                        differ (default 100:600: x264's 60-frame lookahead,
                        and the rest of the repair's 250-frame GOP and the
                        next one, with margin for temporal filters).
  --psnr-crop W:H:X:Y   Crop applied to both pictures before PSNR, to leave the
                        repaired region out of the measurement; ffmpeg crop
                        syntax, e.g. 720:360:0:120 keeps everything below row
                        120. Default: whole picture.
  --min-psnr DB         Flag frames whose PSNR is below this (default 45).
  --work-dir DIR        Where reports are written (default:
                        $VIDEO_PRESERVATION_ROOT/comparisons/reencode_<OLD>_vs_<NEW>).
  --yes                 Run every step without prompting.
  -h, --help            Show this help and exit.
  -V, --version         Show the version and exit.

Reports written to the work directory:
  settings_old.txt, settings_new.txt, audio_hashes.txt, frames.tsv,
  psnr.log, summary.txt

Exit status:
  0  Settings match, audio matches in payload, count and placement, and
     decoded frames are identical or differ only within the window (or,
     without --repair-time, in one span).
  1  Settings or audio differ, or frames differ outside the window.
  2  Usage, dependency, or input error; or a prompt could not be asked.
  3  Stopped at a prompt; the steps that ran are in summary.txt.

Examples:
  compare_reencode.sh --repair-time 00:27:58.577 --psnr-crop 720:360:0:120 old.mp4 new.mp4
  compare_reencode.sh --yes old.mp4 new.mp4

Dependencies:
  ffmpeg, ffprobe, mediainfo, python3, awk, compare_frames.sh and
  probe_x264_settings.sh from this repository
EOF
}

VERSION="1.0.0"

main() {
    set -euo pipefail

    local repair_time="" window="100:600" psnr_crop="" min_psnr=45 work_dir="" yes=false
    local -a inputs=()
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --repair-time) [[ $# -ge 2 ]] || usage_error "--repair-time requires a value"; repair_time=$2; shift 2 ;;
            --window)      [[ $# -ge 2 && "$2" =~ ^[0-9]+:[0-9]+$ ]] || usage_error "--window requires BEFORE:AFTER"; window=$2; shift 2 ;;
            --psnr-crop)   [[ $# -ge 2 && "$2" =~ ^[0-9]+:[0-9]+:[0-9]+:[0-9]+$ ]] || usage_error "--psnr-crop requires W:H:X:Y"; psnr_crop=$2; shift 2 ;;
            --min-psnr)    [[ $# -ge 2 && "$2" =~ ^[0-9]+(\.[0-9]+)?$ ]] || usage_error "--min-psnr requires a number"; min_psnr=$2; shift 2 ;;
            --work-dir)    [[ $# -ge 2 ]] || usage_error "--work-dir requires a directory"; work_dir=$2; shift 2 ;;
            --yes|-y)      yes=true; shift ;;
            -h|--help)     usage; return 0 ;;
            -V|--version)  printf '%s %s\n' "${0##*/}" "$VERSION"; return 0 ;;
            --)            shift; inputs+=("$@"); break ;;
            -*)            usage_error "unknown option: $1" ;;
            *)             inputs+=("$1"); shift ;;
        esac
    done
    [[ ${#inputs[@]} -eq 2 ]] || usage_error "exactly two encodes are required"
    local old="${inputs[0]}" new="${inputs[1]}"
    [[ -f "$old" ]] || { echo "[ERROR] File not found: $old" >&2; return 2; }
    [[ -f "$new" ]] || { echo "[ERROR] File not found: $new" >&2; return 2; }
    old=$(realpath -- "$old"); new=$(realpath -- "$new")

    local script_dir
    script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
    local compare_frames="$script_dir/compare_frames.sh"
    local probe_settings="$script_dir/../probe_x264_settings.sh"
    for cmd in ffmpeg ffprobe mediainfo python3 awk; do
        command -v "$cmd" >/dev/null 2>&1 || { echo "[ERROR] Required command not found: $cmd" >&2; return 2; }
    done
    for tool in "$compare_frames" "$probe_settings"; do
        [[ -x "$tool" ]] || { echo "[ERROR] Repository tool missing: $tool" >&2; return 2; }
    done
    # shellcheck source=../lib/run_lib.sh
    source "$script_dir/../lib/run_lib.sh"

    if [[ -z "$work_dir" ]]; then
        local old_stem new_stem
        old_stem=$(basename -- "${old%.*}"); new_stem=$(basename -- "${new%.*}")
        work_dir="$(run_preservation_root)/comparisons/reencode_${old_stem}_vs_${new_stem}"
    fi
    mkdir -p -- "$work_dir" || { echo "[ERROR] Cannot create work directory: $work_dir" >&2; return 2; }
    work_dir=$(realpath -- "$work_dir")
    local summary="$work_dir/summary.txt"
    : > "$summary"
    note() { printf '%s\n' "$*" | tee -a "$summary"; }

    # confirm STEP DESCRIPTION [no] -- pauses unless --yes; refuses without a
    # terminal. A third argument of "no" makes declining the default.
    confirm() {
        $yes && return 0
        if [[ ! -t 0 ]]; then
            echo "[ERROR] Cannot ask to continue with step $1 because standard input is not a terminal." >&2
            echo "        Re-run interactively or pass --yes to run every step." >&2
            exit 2
        fi
        local reply
        if [[ ${3:-} == no ]]; then
            read -r -p "Continue with step $1 ($2)? [y/N] " reply || reply=""
            [[ $reply =~ ^[Yy] ]] || { echo "Stopped before step $1; summary so far in $summary"; exit 3; }
        else
            read -r -p "Continue with step $1 ($2)? [Y/n] " reply || reply="n"
            [[ -z $reply || $reply =~ ^[Yy] ]] || { echo "Stopped before step $1; summary so far in $summary"; exit 3; }
        fi
    }

    local out_fps_num out_fps_den
    read -r out_fps_num out_fps_den < <(ffprobe -v error -select_streams v:0 -show_entries stream=r_frame_rate \
        -of default=nw=1:nk=1 "$new" | awk -F/ '{print $1, ($2 == "" ? 1 : $2)}')
    # frame_time FRAME -> HH:MM:SS.mmm at the output frame rate, because a
    # frame index means nothing to someone about to seek a player to it.
    frame_time() {
        awk -v f="$1" -v n="$out_fps_num" -v d="$out_fps_den" 'BEGIN {
            t = f * d / n; h = int(t / 3600); m = int((t - h * 3600) / 60); s = t - h * 3600 - m * 60
            printf "%02d:%02d:%06.3f", h, m, s }'
    }
    local repair_frame="" win_lo="" win_hi=""
    if [[ -n "$repair_time" ]]; then
        repair_frame=$(python3 - "$repair_time" "$out_fps_num" "$out_fps_den" <<'PY'
import sys
t, num, den = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
p = t.split(':')
try:
    if len(p) == 1: secs = float(p[0])
    elif len(p) == 2: secs = int(p[0]) * 60 + float(p[1])
    elif len(p) == 3: secs = int(p[0]) * 3600 + int(p[1]) * 60 + float(p[2])
    else: raise ValueError
except ValueError:
    raise SystemExit(f"invalid time: {t}")
print(round(secs * num / den))
PY
        ) || return 2
        win_lo=$(( repair_frame - ${window%%:*} )); (( win_lo >= 0 )) || win_lo=0
        win_hi=$(( repair_frame + ${window##*:} ))
    fi

    note "Old:      $old"
    note "New:      $new"
    note "Reports:  $work_dir"
    if [[ -n "$repair_frame" ]]; then
        note "Repair:   $repair_time = output frame $repair_frame at ${out_fps_num}/${out_fps_den} fps; window $win_lo..$win_hi ($(frame_time "$win_lo") to $(frame_time "$win_hi"))"
    fi
    local status=0

    # ---- Step 1: encoder settings ------------------------------------------
    note ""
    note "=== Step 1: encoder settings ==="
    "$probe_settings" "$old" > "$work_dir/settings_old.txt" 2>&1 || true
    "$probe_settings" "$new" > "$work_dir/settings_new.txt" 2>&1 || true
    local sei_old sei_new
    sei_old=$(grep -m1 -E '^Encoding settings' "$work_dir/settings_old.txt" | sed 's/^[^:]*: //') || true
    sei_new=$(grep -m1 -E '^Encoding settings' "$work_dir/settings_new.txt" | sed 's/^[^:]*: //') || true
    local fields_old fields_new
    fields_old=$(grep -E '^(codec_name|profile|width|height|sample_aspect_ratio|pix_fmt|r_frame_rate)=' "$work_dir/settings_old.txt" | sort)
    fields_new=$(grep -E '^(codec_name|profile|width|height|sample_aspect_ratio|pix_fmt|r_frame_rate)=' "$work_dir/settings_new.txt" | sort)
    local settings_ok=true
    if [[ -z "$sei_old" || -z "$sei_new" ]]; then
        local missing=""
        [[ -n "$sei_old" ]] || missing="old"
        [[ -n "$sei_new" ]] || missing="${missing:+$missing and }new"
        note "x264 SEI:  missing in $missing -- cannot confirm identical encoder settings"
        settings_ok=false
    elif [[ "$sei_old" == "$sei_new" ]]; then
        note "x264 SEI:  identical ($(tr '/' '\n' <<<"$sei_old" | grep -c .) parameters)"
    else
        note "x264 SEI:  DIFFER"
        diff <(tr '/' '\n' <<<"$sei_old" | sed 's/^ *//') <(tr '/' '\n' <<<"$sei_new" | sed 's/^ *//') \
            | grep -E '^[<>]' | sed 's/^</  old: /; s/^>/  new: /' | tee -a "$summary" || true
        settings_ok=false
    fi
    if [[ "$fields_old" == "$fields_new" ]]; then
        note "Stream:    identical ($(tr '\n' ' ' <<<"$fields_old" | sed 's/ $//'))"
    else
        note "Stream:    DIFFER"
        diff <(echo "$fields_old") <(echo "$fields_new") | grep -E '^[<>]' | sed 's/^</  old: /; s/^>/  new: /' | tee -a "$summary" || true
        settings_ok=false
    fi
    echo "Counting video packets (reads both files once)..."
    local n_old n_new
    n_old=$(ffprobe -v error -select_streams v:0 -count_packets -show_entries stream=nb_read_packets -of default=nw=1:nk=1 "$old")
    n_new=$(ffprobe -v error -select_streams v:0 -count_packets -show_entries stream=nb_read_packets -of default=nw=1:nk=1 "$new")
    if [[ "$n_old" == "$n_new" ]]; then
        note "Frames:    $n_old in both"
    else
        note "Frames:    DIFFER: old $n_old, new $n_new"
        settings_ok=false
    fi
    $settings_ok || status=1
    if $settings_ok; then
        note "Step 1:    settings match"
    else
        note "Step 1:    settings differ -- every frame will differ, so frame identity (step 3)"
        note "           cannot locate the repair and is skipped. PSNR over the whole file (step 4)"
        note "           can still show whether the pictures are equivalent outside the repair."
    fi

    confirm 2 "audio stream hash"

    # ---- Step 2: audio -----------------------------------------------------
    # Every audio stream must match in payload and in placement. streamhash
    # covers the bytes of each stream; the stream count catches a dropped or
    # added track; and the start and end of each stream relative to the video
    # catch a remux that shifted the audio (an edit list, -itsoffset) while
    # leaving every byte of it unchanged.
    note ""
    note "=== Step 2: audio streams ==="
    audio_hashes() {
        ffmpeg -nostdin -v error -i "$1" -map '0:a?' -c copy -f streamhash -hash sha256 - 2>/dev/null \
            | sed -n 's/^\([0-9]*\),a,SHA256=\(.*\)$/\1 \2/p'
    }
    # stream_edges FILE SPEC -> "start end packet": first pts, last pts+duration
    # and the longest packet, from the head and the final 15 s, without a
    # full scan. Works for MP4 and MKV alike.
    stream_edges() {
        local file=$1 spec=$2 dur tail_from
        dur=$(ffprobe -v error -show_entries format=duration -of csv=p=0 "$file" 2>/dev/null)
        tail_from=$(awk -v d="${dur:-0}" 'BEGIN { s=d-15; if (s<0) s=0; printf "%.3f", s }')
        { ffprobe -v error -select_streams "$spec" -read_intervals '%+#40' \
              -show_entries packet=pts_time,duration_time -of csv=p=0 "$file" 2>/dev/null
          ffprobe -v error -select_streams "$spec" -read_intervals "${tail_from}%+#4000" \
              -show_entries packet=pts_time,duration_time -of csv=p=0 "$file" 2>/dev/null
        } | awk -F, 'BEGIN { start=""; end=""; pkt=0 }
            $1 ~ /^-?[0-9.]+$/ { d=($2 ~ /^[0-9.]+$/ ? $2 : 0)
                if (start=="" || $1<start) start=$1; if ($1+d>end) end=$1+d; if (d>pkt) pkt=d }
            END { if (start!="") printf "%.6f %.6f %.6f\n", start, end, pkt }'
    }
    local hashes_old hashes_new n_audio_old n_audio_new audio_ok=true
    hashes_old=$(audio_hashes "$old"); hashes_new=$(audio_hashes "$new")
    n_audio_old=$(grep -c . <<<"$hashes_old" || true); n_audio_new=$(grep -c . <<<"$hashes_new" || true)
    { printf 'old\n%s\nnew\n%s\n' "$hashes_old" "$hashes_new"; } > "$work_dir/audio_hashes.txt"
    if (( n_audio_old == 0 && n_audio_new == 0 )); then
        note "Audio:     neither file has an audio stream"
    elif (( n_audio_old != n_audio_new )); then
        note "Audio:     DIFFER: old has $n_audio_old stream(s), new has $n_audio_new"
        audio_ok=false
    elif [[ "$hashes_old" == "$hashes_new" ]]; then
        note "Audio:     $n_audio_old stream(s), every compressed payload identical"
    else
        note "Audio:     DIFFER in payload"
        paste <(echo "$hashes_old") <(echo "$hashes_new") | awk '$2 != $4 { printf "  stream %s: old %s... new %s...\n", $1, substr($2,1,16), substr($4,1,16) }' | tee -a "$summary"
        audio_ok=false
    fi
    if (( n_audio_old > 0 && n_audio_old == n_audio_new )); then
        local v_old v_new i a_old a_new
        v_old=$(stream_edges "$old" v:0); v_new=$(stream_edges "$new" v:0)
        for (( i = 0; i < n_audio_old; i++ )); do
            a_old=$(stream_edges "$old" "a:$i"); a_new=$(stream_edges "$new" "a:$i")
            if [[ -z $v_old || -z $v_new || -z $a_old || -z $a_new ]]; then
                note "Timing:    stream $i: could not read packet timestamps"; audio_ok=false; continue
            fi
            # One audio packet plus 1 ms: codec framing, not a shift.
            python3 - "$i" "$v_old" "$a_old" "$v_new" "$a_new" <<'PY' | tee -a "$summary" || audio_ok=false
import sys
i = sys.argv[1]
vo, ao, vn, an = (list(map(float, sys.argv[k].split())) for k in (2, 3, 4, 5))
tol = max(ao[2], an[2]) + 0.001
rel_start_o, rel_end_o = ao[0] - vo[0], ao[1] - vo[1]
rel_start_n, rel_end_n = an[0] - vn[0], an[1] - vn[1]
ds, de = abs(rel_start_n - rel_start_o), abs(rel_end_n - rel_end_o)
ok = ds <= tol and de <= tol
verdict = "identical placement" if ok else "DIFFER"
print(f"Timing:    stream {i}: starts {rel_start_o:+.3f}s / ends {rel_end_o:+.3f}s relative to video in old, "
      f"{rel_start_n:+.3f}s / {rel_end_n:+.3f}s in new; {verdict} (tolerance {tol:.3f}s = one audio packet + 1 ms)")
sys.exit(0 if ok else 1)
PY
        done
    fi
    $audio_ok || status=1
    note "Step 2:    $($audio_ok && echo 'audio matches in payload, count and placement' || echo 'audio differs')"

    local frames_rc=0 diff_count=0 diff_lo="" diff_hi="" ranges="" outside=0 outside_list=""
    if ! $settings_ok; then
        note ""
        note "=== Step 3: decoded frame identity === skipped: encoder settings differ (step 1)"
        frames_rc=1; diff_lo=0; diff_hi=$(( n_new - 1 )); diff_count=$n_new
        confirm 4 "PSNR of every frame, 0..$diff_hi, the only comparison left$([[ -n $psnr_crop ]] && echo ", picture cropped to $psnr_crop"); about a minute per hour of SD video" no
    else
    confirm 3 "decode and SHA-256 every frame of both files; about 8 minutes per hour of SD video"

    # ---- Step 3: decoded frame identity ------------------------------------
    note ""
    note "=== Step 3: decoded frame identity ==="
    rm -f -- "$work_dir/frames.tsv"
    "$compare_frames" --report "$work_dir/frames.tsv" "$old" "$new" > "$work_dir/frames.log" 2>&1 </dev/null || frames_rc=$?
    if (( frames_rc == 0 )); then
        note "Frames:    every decoded frame is identical"
    elif (( frames_rc == 1 )); then
        # Frame indices from the report; MISSING rows count as differences.
        read -r diff_count diff_lo diff_hi ranges outside outside_list < <(python3 - "$work_dir/frames.tsv" "${win_lo:-}" "${win_hi:-}" "$out_fps_num" "$out_fps_den" <<'PY'
import sys
path, lo, hi, num, den = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4]), int(sys.argv[5])
def tc(f):
    t = f * den / num
    return "%02d:%02d:%06.3f" % (t // 3600, t % 3600 // 60, t % 60)
frames = sorted({int(l.split('\t')[0]) for l in open(path).read().splitlines()[1:] if l.strip()})
ranges, start, prev = [], None, None
for f in frames:
    if start is None: start = prev = f
    elif f == prev + 1: prev = f
    else: ranges.append((start, prev)); start = prev = f
if start is not None: ranges.append((start, prev))
# '~' stands for a space: the caller reads these fields whitespace-separated.
rtxt = ",".join(f"{a}-{b}~({tc(a)}~to~{tc(b)})" if a != b else f"{a}~({tc(a)})" for a, b in ranges[:20]) + ("..." if len(ranges) > 20 else "")
if lo and hi:
    out = [f for f in frames if f < int(lo) or f > int(hi)]
else:
    out = []
otxt = ",".join(f"{f}~({tc(f)})" for f in out[:20]) + ("..." if len(out) > 20 else "")
print(len(frames), frames[0], frames[-1], rtxt or "-", len(out), otxt or "-")
PY
        )
        note "Frames:    $diff_count differ, spanning $diff_lo..$diff_hi = $(frame_time "$diff_lo") to $(frame_time "$(( diff_hi + 1 ))") ($(( diff_hi - diff_lo + 1 )) positions, $(awk -v n=$(( diff_hi - diff_lo + 1 )) -v a="$out_fps_num" -v b="$out_fps_den" 'BEGIN { printf "%.1f", n * b / a }') s)"
        ranges=${ranges//\~/ }; outside_list=${outside_list//\~/ }
        note "Ranges:    ${ranges//,/, }"
        note "Report:    $work_dir/frames.tsv"
        if [[ -n "$repair_frame" ]]; then
            if (( outside == 0 )); then
                note "Window:    all differing frames lie within $win_lo..$win_hi ($(frame_time "$win_lo") to $(frame_time "$win_hi"))"
            else
                note "Window:    $outside differing frame(s) OUTSIDE $win_lo..$win_hi ($(frame_time "$win_lo") to $(frame_time "$win_hi")): ${outside_list//,/, }"
                status=1
            fi
        fi
    else
        note "[ERROR] compare_frames.sh failed (exit $frames_rc); see $work_dir/frames.log"
        return 2
    fi
    note "Step 3:    $(
        if (( frames_rc == 0 )); then echo 'identical'
        elif [[ -n "$repair_frame" ]]; then (( outside == 0 )) && echo 'differences confined to the window' || echo 'differences outside the window'
        else echo "differences in one span" ; fi)"

    if (( frames_rc == 0 )); then
        note ""
        note "Step 4 skipped: nothing differs to measure."
        note ""
        note "Result:    $( (( status == 0 )) && echo 'PASS' || echo 'FAIL (see steps 1-2)')"
        return "$status"
    fi

    fi  # settings_ok

    # ---- Step 4: PSNR over the differing span ------------------------------
    local span_lo span_hi
    if $settings_ok && [[ -n "$repair_frame" ]] && (( outside == 0 )); then
        span_lo=$win_lo; span_hi=$win_hi
    else
        span_lo=$diff_lo; span_hi=$diff_hi
    fi
    (( span_hi < n_new )) || span_hi=$(( n_new - 1 ))
    $settings_ok && confirm 4 "PSNR of frames $span_lo..$span_hi, $(frame_time "$span_lo") to $(frame_time "$span_hi")$([[ -n $psnr_crop ]] && echo ", picture cropped to $psnr_crop")"

    note ""
    note "=== Step 4: PSNR over frames $span_lo..$span_hi ($(frame_time "$span_lo") to $(frame_time "$span_hi")) ==="
    local crop_f=""
    [[ -z "$psnr_crop" ]] || crop_f="crop=${psnr_crop},"
    # trim by frame index is exact for both inputs; decoding from the start
    # to reach the span costs about a minute per hour of SD H.264 but never
    # misaligns the pair. Only the video is mapped: with audio also routed to
    # the null muxer, its packets queue up while trim discards video and
    # ffmpeg aborts with "Too many packets buffered". -frames:v ends the run
    # once the span has been measured instead of decoding to the end.
    # The stats path goes into filter syntax, where ':' and other characters
    # are separators, so ffmpeg runs in the work directory and names the file
    # relatively; the inputs are absolute paths.
    local span_frames=$(( span_hi - span_lo + 1 ))
    ( cd -- "$work_dir" && ffmpeg -nostdin -v error -i "$old" -i "$new" -lavfi \
        "[0:v]trim=start_frame=${span_lo}:end_frame=$(( span_hi + 1 )),setpts=PTS-STARTPTS,${crop_f}format=yuv420p[a];[1:v]trim=start_frame=${span_lo}:end_frame=$(( span_hi + 1 )),setpts=PTS-STARTPTS,${crop_f}format=yuv420p[b];[a][b]psnr=stats_file=psnr.log[out]" \
        -map '[out]' -an -frames:v "$span_frames" -f null - ) || { note "[ERROR] ffmpeg psnr pass failed"; return 2; }
    python3 - "$work_dir/psnr.log" "$span_lo" "$min_psnr" "${repair_frame:-}" "${win_lo:-}" "${win_hi:-}" "$out_fps_num" "$out_fps_den" <<'PY' | tee -a "$summary"
import sys, math
path, span_lo, min_psnr, repair, lo, hi = sys.argv[1], int(sys.argv[2]), float(sys.argv[3]), sys.argv[4], sys.argv[5], sys.argv[6]
num, den = int(sys.argv[7]), int(sys.argv[8])
def tc(f):
    t = f * den / num
    return "%02d:%02d:%06.3f" % (t // 3600, t % 3600 // 60, t % 60)
rows = []
for line in open(path):
    kv = dict(tok.split(':', 1) for tok in line.split())
    n = int(kv['n']) - 1 + span_lo
    v = kv.get('psnr_avg', 'inf')
    rows.append((n, math.inf if v == 'inf' else float(v)))
ident = [n for n, p in rows if p == math.inf]
finite = [(n, p) for n, p in rows if p != math.inf]
print(f"Measured:  {len(rows)} frames; {len(ident)} identical; {len(finite)} differ")
def describe(label, subset):
    if not subset:
        return
    worst = min(subset, key=lambda r: r[1])
    low = [(n, p) for n, p in subset if p < min_psnr]
    first, last = min(n for n, _ in subset), max(n for n, _ in subset)
    print(f"{label:<11}{len(subset)} differing frame(s) between {tc(first)} and {tc(last)}; "
          f"lowest {worst[1]:.2f} dB at {tc(worst[0])} (frame {worst[0]}); {len(low)} below {min_psnr:g} dB"
          + (": " + ", ".join(f"{tc(n)} ({p:.1f})" for n, p in low[:12]) + ("..." if len(low) > 12 else "") if low else ""))
if lo and hi:
    describe("Outside:", [(n, p) for n, p in finite if n < int(lo) or n > int(hi)])
    describe("Inside:", [(n, p) for n, p in finite if int(lo) <= n <= int(hi)])
else:
    describe("Overall:", finite)
if repair:
    near = [(n, p) for n, p in finite if abs(n - int(repair)) <= 4]
    if near:
        print(f"At repair: {tc(int(repair))} (frame {int(repair)}): "
              + ", ".join(f"{n - int(repair):+d}={p:.1f}" for n, p in near) + " dB, by frame offset")
PY
    note "Step 4:    done; per-frame values in $work_dir/psnr.log"

    note ""
    if ! $settings_ok; then
        note "Result:    FAIL -- encoder settings differ (step 1); the PSNR above is how close the pictures are, not proof of the same encode"
    elif (( status != 0 )); then
        note "Result:    FAIL -- see the steps marked DIFFER or OUTSIDE"
    elif [[ -n "$repair_frame" ]]; then
        note "Result:    PASS -- differences confined to the window around the repair"
    else
        note "Result:    PASS on settings and audio; frames differ between $(frame_time "$diff_lo") and $(frame_time "$(( diff_hi + 1 ))") (no --repair-time to judge that against)"
    fi
    return "$status"
}

usage_error() {
    printf '[ERROR] %s\n' "$*" >&2
    printf "Try '%s --help' for more information.\n" "${0##*/}" >&2
    exit 2
}

# Run main only when executed, not when sourced, so tests can load the
# functions above without invoking the tool.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
