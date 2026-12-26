#!/usr/bin/env bash
# Unit tests for shell functions, exercised in-process.
# Version: 1.0.0
#
# These source a tool and call its functions directly. That is only possible
# because each tool keeps its work in main() and calls it only from the guard
#   if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; exit $?; fi
# so loading the file defines its functions without running the tool. The last
# section checks that every tracked tool is built that way.
#
# Usage: tests/run_unit_tests.sh [--require-deps]
#   --require-deps  Fail, rather than skip, a check whose tool is missing
#                   (shfmt, which the structure check reads).
#   -h, --help      Print this help and exit.
#   -V, --version   Print version and exit.

{
main() {
set -uo pipefail

VERSION="1.0.0"
REQUIRE_DEPS=false
while (($#)); do
    case $1 in
        --require-deps) REQUIRE_DEPS=true; shift ;;
        -V|--version) printf '%s %s\n' "${0##*/}" "$VERSION"; exit 0 ;;
        -h|--help) awk 'NR<3{next} /^#/{sub(/^# ?/,""); print; next} {exit}' "$0"; exit 0 ;;
        *) printf '[ERROR] Unknown option: %s\n' "$1" >&2
           printf "Try '%s --help' for more information.\n" "${0##*/}" >&2; exit 2 ;;
    esac
done

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
cd "$ROOT" || exit 1
# The test environment from tests/setup_env.sh, when there is one.
# shellcheck source=tests/lib/python_env.sh
source "$ROOT/tests/lib/python_env.sh"
use_repo_venv "$ROOT"
PASS=0; FAIL=0; SKIP=0
declare -a FAILURES=()

# Every assertion prints its own line. There are few enough of these that a
# reader should be able to see exactly which behaviours were checked, rather
# than only a total at the end.
ok()  { PASS=$((PASS+1)); printf '  %-64s ok\n' "$1"; return 0; }
no()  { FAIL=$((FAIL+1)); FAILURES+=("${1}${2:+ -- $2}")
        printf '  %-64s FAIL\n' "$1"
        [[ -n ${2-} ]] && printf '      %s\n' "$2"
        return 0; }
skip() { SKIP=$((SKIP+1)); printf '  %-64s skipped\n' "$1"
        [[ -n ${2-} ]] && printf '      %s\n' "$2"
        return 0; }
is()  { # is <label> <expected> <actual>
    [[ $2 == "$3" ]] && ok "$1" || no "$1" "expected '$2', got '$3'"; }

# The second argument names what is under test. A reader should not have to
# infer which script a function like human_size() came from.
section() { printf '\n  -- %s\n     in %s\n' "$1" "$2"; }


# State the scope up front. This suite loads functions out of a few tools and
# calls them directly; it is deliberately narrow, and a reader should not
# mistake it for coverage of the whole repository. Every other script's
# behaviour is asserted by run_tests.sh (interface) and run_functional_tests.sh
# (output).
printf 'Unit tests\n'
printf 'Section headings name the script each function is defined in.\n'

TRIM="$ROOT/dvd_preservation/dvd_trim.sh"

# ------------------------------------------------------------- long timestamps
# awk's bare `print` uses OFMT "%.6g" -- six SIGNIFICANT digits -- so the
# fractional precision it keeps shrinks as the timestamp grows. The error is
# sub-frame on a typical tape (6362.799767 prints 6362.8, 0.000233s, 0.007
# frames) and reaches about 1.5 NTSC frames near five integer digits, which is
# enough to move an exact boundary onto a different frame. Every media fixture
# in this suite is a few seconds long, so no end-to-end test can reach the range
# where it matters, while the tool's real input is hour-long tapes.
section "seconds arithmetic past 999s" "dvd_trim.sh"
add_s() { ( set +u; source "$TRIM" >/dev/null 2>&1; add_seconds "$1" "$2" ) 2>/dev/null; }
sub_s() { ( set +u; source "$TRIM" >/dev/null 2>&1; subtract_seconds_floor "$1" "$2" ) 2>/dev/null; }
is "add_seconds: keeps decimals past 999s"   "6362.799767" "$(add_s 6362.789767 0.01)"
is "add_seconds: keeps decimals past 9999s"  "12345.678900" "$(add_s 12345.668900 0.01)"
is "add_seconds: exact at a short duration"  "2.510000"    "$(add_s 2.5 0.01)"
is "subtract_seconds_floor: keeps decimals"  "6352.789767" "$(sub_s 6362.789767 10)"
is "subtract_seconds_floor: clamps at zero"  "0.000000"    "$(sub_s 5 10)"
is "add_seconds: a frame step stays exact"    "6362.823134" "$(add_s 6362.789767 0.033367)"
# The near-worst realistic case, measured rather than asserted: at five integer
# digits a bare print gives 12345.6 for this sum, 0.049999s low -- 1.498 NTSC
# frames, and the one magnitude where the rounding alone can select a different
# frame. Below this it is a fraction of a frame; the fixed-decimal contract is
# what makes the result the same at every magnitude.
is "add_seconds: exact where rounding costs a frame" "12345.649999" "$(add_s 12345.639999 0.01)"

# The same OFMT trap in the content-range probe, which is where the tool decides
# whether a requested time is inside the recording at all. avg_frame_rate is a
# division, so a bare print gives "29.97" for 30000/1001 -- 0.216 frames of
# drift in CONTENT_LAST_FRAME over a two-hour tape. These pin the formats the
# probe now uses.
probe_fmt() { awk -v n="$1" -v f="$2" -v s="$3" 'BEGIN {printf "%d %.9f %.6f", n+0, f+0, s+0}'; }
is "range probe: frame rate keeps its repeating decimals" \
   "216000 29.970029970 0.533367" "$(probe_fmt 216000 "$(awk 'BEGIN{printf "%.12f", 30000/1001}')" 0.533367)"
is "range probe: a large start time is not rounded" \
   "216000 29.970029970 12345.639999" "$(probe_fmt 216000 "$(awk 'BEGIN{printf "%.12f", 30000/1001}')" 12345.639999)"

# END_KF, the keyframe every seek is measured from. The value reaches awk as a
# field, which prints verbatim -- until some edit does arithmetic on it, when
# OFMT applies. The explicit format is what these pin, at a magnitude no media
# fixture in this suite can reach.
kf() { ( set +u; source "$TRIM" >/dev/null 2>&1; keyframe_before "$1" ) 2>/dev/null; }
is "keyframe_before: full precision past 999s" "1 6362.789767" \
   "$(printf '1.0\n6362.789767\n7000.5\n' | kf 6999)"
is "keyframe_before: full precision past 9999s" "1 12345.639999" \
   "$(printf '1.0\n12345.639999\n99999.0\n' | kf 20000)"
is "keyframe_before: a short timestamp is unchanged" "1 2.468633" \
   "$(printf '1.0\n2.468633\n' | kf 2.5)"
# No keyframe before the threshold must stay distinguishable from one at zero:
# the caller refuses the trim on an empty END_KF. Asserted the way the caller
# consumes it -- through `read` -- rather than on the raw separator the two
# empty fields produce.
kf_read() {
    local idx val
    read -r idx val <<< "$(printf '%s' "$1" | kf "$2")"
    printf '[%s][%s]' "$idx" "$val"
}
is "keyframe_before: no match reads as two empty fields" "[][]" \
   "$(kf_read '9000.0' 100)"
is "keyframe_before: a match reads as index and timestamp" "[1][6362.789767]" \
   "$(kf_read '1.0
6362.789767
7000.5' 6999)"

# ---------------------------------------------------------------- dvd seam
# dvd_trim.sh splices a stream-copied kept segment to a re-encoded tail-out with
# the concat demuxer, and what to do about the result is a three-way decision.
# Only one branch is reachable in any given environment -- this one retains
# every frame at the join, so the drop-and-recover path never runs here -- and
# that is exactly the branch another build, stream shape or muxing might need.
# Testing the decision directly is the only way to pin it; an end-to-end fixture
# cannot reach it at all.
section "splice seam decision" "dvd_trim.sh"
verdict() { ( set +u; source "$TRIM" >/dev/null 2>&1; seam_verdict "$1" "$2" ) 2>/dev/null; }
is "seam_verdict: the expected count is accepted"          "accept" "$(verdict 47 47)"
is "seam_verdict: one short means the seam dropped a frame" "retry"  "$(verdict 47 46)"
is "seam_verdict: one over is refused, not tolerated"      "refuse" "$(verdict 47 48)"
is "seam_verdict: two short is refused"                    "refuse" "$(verdict 47 45)"
is "seam_verdict: an empty result is refused"              "refuse" "$(verdict 47 0)"
# The historical check accepted expected-1 outright. That is what let a pad
# that was never dropped pass as a correct drop, so the distinction between
# "retry" and "accept" is the whole point of the function.
is "seam_verdict: one short is not an acceptance"          "retry"  "$(verdict 1 0)"

# ------------------------------------------------------- corruption patterns
section "corruption signatures" "the DVD tools that scan ffmpeg output"
# The same fix had to be applied twice during development: the pattern list
# matched NONE of the real ffmpeg messages that say "corrupt" rather than
# "corrupted", confirmed against a deliberately corrupted file. The
# "expacc ... is out-of-range" term likewise had to be copied between tools
# after being added to only one of them.
#
# Each tool carries its own copy of the list, so they can drift apart. A tool
# that cannot recognise a known signature reports a damaged disc as clean,
# which is the worst failure available to this toolchain -- and one that
# matches a benign message stops a clean disc from being processed at all.
corruption_corpus() {
    # The last five isolate the corrupt(ed)? (frame|packet|picture) alternative.
    # Nothing else in the list reaches it: the "Packet corrupt" and
    # "corrupt (input|decoded)" entries are satisfied by their own alternatives,
    # so a broken quantifier there stayed invisible. It was in fact broken --
    # written corrupted? (frame|...), where ? binds only to the d, matching
    # "corrupte"/"corrupted" and never plain "corrupt frame".
    cat <<'SIGNATURES'
Packet corrupt (stream = 0, dts = 12345).
corrupt input packet in stream 0
corrupt decoded frame in stream 0
[mpeg2video @ 0x55] expacc 41 is out-of-range
error while decoding MB 12 34, bytestream -7
Invalid data found when processing input
corrupt frame
corrupt packet
corrupt picture
corrupted frame
corrupted packet
SIGNATURES
}
clean_corpus() {
    # These fire on perfectly healthy multi-segment MPEG from an ordinary
    # multi-VOB extraction, purely from the segment boundary. The tools
    # document deliberately excluding them: anchoring on them produced false
    # positives on clean files.
    cat <<'CLEAN'
Error submitting packet to decoder
[mpegts @ 0x55] Non-monotonic DTS in output stream 0:0
queue input is backward in time
CLEAN
}
corruption_tools=(dvd_preservation/dvd_extract.sh
                  dvd_preservation/dvd_remove_segment.sh
                  dvd_preservation/dvd_transcode.sh
                  dvd_preservation/dvd_rescue_encode.sh
                  dvd_preservation/dvd_add_chapters.sh)
for script in "${corruption_tools[@]}"; do
    name=${script##*/}
    # A missing expected script is a defect in this list, not a reason to skip.
    if [[ ! -f $script ]]; then
        no "$name: present for corruption-signature checking" "no such file: $script"
        continue
    fi
    # Read the tool's own list rather than restating it: a copy here would keep
    # passing after the real list drifted.
    patterns=$(sed -n "s/^CORRUPTION_PATTERNS='\(.*\)'$/\1/p" "$script" | head -1)
    if [[ -z $patterns ]]; then
        no "$name: exposes a corruption pattern list" "no single-line CORRUPTION_PATTERNS= found"
        continue
    fi

    unmatched=()
    while IFS= read -r signature; do
        [[ -z $signature ]] && continue
        grep -qiE "$patterns" <<<"$signature" || unmatched+=("$signature")
    done < <(corruption_corpus)
    ((${#unmatched[@]} == 0)) \
        && ok "$name: recognises every documented corruption signature" \
        || no "$name: recognises every documented corruption signature" \
              "misses ${#unmatched[@]}: ${unmatched[0]}"

    false_hits=()
    while IFS= read -r benign; do
        [[ -z $benign ]] && continue
        grep -qiE "$patterns" <<<"$benign" && false_hits+=("$benign")
    done < <(clean_corpus)
    ((${#false_hits[@]} == 0)) \
        && ok "$name: ignores benign segment-boundary messages" \
        || no "$name: ignores benign segment-boundary messages" \
              "matches ${#false_hits[@]}: ${false_hits[0]}"

    # The list must actually be consulted. These tools define the detector
    # inside main(), so it cannot be sourced; extract just the function and the
    # pattern assignment, then drive the real function over a corrupt and a
    # benign log. Two flag conventions exist -- CORRUPTION_HIT and
    # SOURCE_CORRUPTION_DETECTED -- so both are cleared and either may be set.
    # dvd_rescue_encode.sh has no such function: it hands the pattern string to
    # an embedded analyser, so it is checked for that usage instead.
    if grep -q 'check_for_source_corruption()' "$script"; then
        behaviour=$(
            set +u
            eval "$(awk '
                /^CORRUPTION_PATTERNS=/ { print; next }
                /^[[:space:]]*check_for_source_corruption\(\)[[:space:]]*\{/ { grab = 1; depth = 0 }
                grab {
                    print
                    depth += gsub(/\{/, "{")
                    depth -= gsub(/\}/, "}")
                    if (depth <= 0) grab = 0
                }' "$script")" 2>/dev/null
            declare -F check_for_source_corruption >/dev/null || { echo unextractable; exit 0; }
            bad=$(mktemp); good=$(mktemp)
            printf 'Packet corrupt (stream = 0, dts = 12345).\n' >"$bad"
            printf 'Error submitting packet to decoder\n' >"$good"
            verdict() {
                CORRUPTION_HIT=false; SOURCE_CORRUPTION_DETECTED=false
                check_for_source_corruption "$1" >/dev/null 2>&1
                [[ $CORRUPTION_HIT == true || $SOURCE_CORRUPTION_DETECTED == true ]] \
                    && echo true || echo false
            }
            printf '%s/%s\n' "$(verdict "$bad")" "$(verdict "$good")"
            rm -f "$bad" "$good"
        )
        case $behaviour in
            true/false) ok "$name: its detector acts on the list" ;;
            unextractable) no "$name: its detector acts on the list" \
                              "check_for_source_corruption could not be extracted" ;;
            *) no "$name: its detector acts on the list" \
                  "corrupt/benign verdicts were $behaviour, expected true/false" ;;
        esac
    elif grep -q '"\$CORRUPTION_PATTERNS"' "$script"; then
        ok "$name: passes its pattern list to an analyser"
    else
        no "$name: consults its pattern list" "CORRUPTION_PATTERNS is declared but never used"
    fi
done

# ---------------------------------------------------------------- capture grouping
section "late embedded time report" "lib/capture_grouping.sh"
# A capture whose first frame has no usable time is reported with the frame the
# time was recovered from. dv_recording_time.py's note may carry ";packs_*"
# parts after the recovery note, which are not part of the frame number.
late_report() { ( set +u; source "$ROOT/lib/capture_grouping.sh" >/dev/null 2>&1
    CAP_SOURCE_NOUN=subcode; CAP_EMBEDDED_TERM="DV subcode time"
    CAP_ANOMALY_FILE=(/x/cap.dv); CAP_ANOMALY_KIND=(late_embedded)
    CAP_ANOMALY_NAME_DT=("2004-05-02 16:52:00"); CAP_ANOMALY_PROBE_DT=("2004-05-02 16:52:12")
    CAP_ANOMALY_DETAIL=(VAUX); CAP_ANOMALY_NOTE=("$1")
    cap_describe_anomaly 0 ) 2>&1; }
is "late_embedded: the recovered frame is reported" \
   "    subcode first valid: 2004-05-02 16:52:12  (frame 12)" \
   "$(late_report 'recovered_after_missing_head:12' | grep 'first valid')"
is "late_embedded: date-pack parts are not the frame number" \
   "    subcode first valid: 2004-05-02 16:52:12  (frame 12)" \
   "$(late_report 'recovered_after_missing_head:12;packs_1970=VAUX,SSYB;packs_blank=AAUX' | grep 'first valid')"
is "late_embedded: the report runs nothing as a command" "" \
   "$(late_report 'recovered_after_missing_head:12' | grep -i 'command not found')"

# ---------------------------------------------------------------- guard itself
section "source guard" "every tracked tool"
# The guard is what makes every test above possible. Every tracked script is a
# tool, test runners included, except the libraries under lib/ and tests/lib/,
# which are only ever sourced. The rules are read from shfmt's syntax tree, not
# from the text, so a comment, a second command on a line or a second group
# cannot hide anything:
#   - one outer { group holds main()'s definition and ends with the guard, and
#     nothing follows the group, so Bash has parsed it all before anything runs
#   - outside main() there are only function definitions and assignments that
#     run nothing -- no command or process substitution
#   - main is called once in the whole file, by the guard
# Sourcing the tool in a scratch home must then return 0 with main() defined,
# print nothing, create nothing, and leave the caller's shell options, traps,
# directory and umask as they were.
STRUCTURE_RULES=$(cat <<'PY'
import json, re, sys
GUARD = 'if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@" exit $? fi'.split()
src = open(sys.argv[1], "rb").read()
top = json.load(sys.stdin).get("Stmts") or []

def text(node):
    return src[node["Pos"]["Offset"]:node["End"]["Offset"]].decode("utf-8", "replace")

def walk(node):
    if isinstance(node, dict):
        yield node
        for value in node.values():
            yield from walk(value)
    elif isinstance(node, list):
        for value in node:
            yield from walk(value)

def is_main(stmt):
    cmd = stmt["Cmd"]
    return cmd.get("Type") == "FuncDecl" and cmd["Name"]["Value"] == "main"

def runs_nothing(stmt):
    cmd = stmt["Cmd"]
    if stmt.get("Background") or stmt.get("Coprocess") or stmt.get("Negated") or stmt.get("Redirs"):
        return False
    if cmd.get("Type") == "FuncDecl":
        return True
    return (cmd.get("Type") == "CallExpr" and not cmd.get("Args")
            and not any(n.get("Type") in ("CmdSubst", "ProcSubst") for n in walk(cmd.get("Assigns"))))

groups = [s for s in top if s["Cmd"].get("Type") == "Block" and any(map(is_main, s["Cmd"]["Stmts"]))]
if not groups:
    print("defines main() outside an outer { group" if any(map(is_main, top)) else "defines no main()")
    sys.exit()
group = groups[0]
at = top.index(group)
inner = group["Cmd"]["Stmts"]
if at != len(top) - 1:
    print(f"runs code after the outer group (line {top[at + 1]['Pos']['Line']})")
if inner and text(inner[-1]).split() == GUARD:
    inner = inner[:-1]
else:
    print("does not end the outer group with the guard")
for stmt in top[:at] + inner:
    if not is_main(stmt) and not runs_nothing(stmt):
        print(f"runs {text(stmt).splitlines()[0].strip()[:40]!r} outside main() (line {stmt['Pos']['Line']})")
mains = sum(1 for n in walk(top) if n.get("Type") == "FuncDecl" and n["Name"]["Value"] == "main")
if mains > 1:
    print(f"defines main() {mains} times")
def literal(word):
    """The word as Bash sees it after quote removal, or None if it expands anything."""
    out = []
    for part in word.get("Parts") or []:
        kind = part.get("Type")
        if kind == "Lit":
            out.append(re.sub(r"\\(.)", r"\1", part["Value"]))
        elif kind == "SglQuoted":
            out.append(part.get("Value", ""))
        elif kind == "DblQuoted" and all(p.get("Type") == "Lit" for p in part.get("Parts") or []):
            out.append("".join(re.sub(r'\\([$`"\\])', r"\1", p["Value"]) for p in part.get("Parts") or []))
        else:
            return None
    return "".join(out)

def calls_main(call):
    # A call written "main", 'main', \main or m"ain", or handed to eval. A name
    # that only a variable holds cannot be seen without running the tool.
    words = [literal(w) for w in call.get("Args") or []]
    if words[:1] == ["main"]:
        return True
    return words[:1] == ["eval"] and " ".join(w or "" for w in words[1:]).split()[:1] == ["main"]

calls = sum(1 for n in walk(top) if n.get("Type") == "CallExpr" and calls_main(n))
if calls != 1:
    print(f"calls main {calls} times; only the guard may")
PY
)
# conformance FILE prints why FILE does not conform, one reason a line, or nothing.
conformance() {
    local f=$1 path tree sandbox out result created
    path=$(realpath -- "$f")
    if ! tree=$(shfmt -ln bash -tojson < "$f" 2>/dev/null); then
        if bash -n "$f" 2>/dev/null; then
            echo "shfmt cannot parse it, so its structure is unchecked: $(shfmt -ln bash < "$f" 2>&1 >/dev/null | head -1)"
        else
            echo "does not parse"
        fi
        return 0
    fi
    python3 -c "$STRUCTURE_RULES" "$f" <<<"$tree"
    if ! sandbox=$(mktemp -d) || ! out=$(mktemp -d); then
        echo "no scratch directory"; return 0
    fi
    # The state is written from the shell itself: inside $( ) Bash turns
    # errexit off, so a captured `set -o` would never show it switched on.
    # shellcheck disable=SC2016 # the program is expanded by the inner bash
    result=$(cd "$sandbox" && HOME=$sandbox VIDEO_PRESERVATION_ROOT=$sandbox timeout 20 bash -c '
        state() { set -o; shopt; trap -p; printf "pwd %s\numask %s\n" "$PWD" "$(umask)"; }
        state >"$2/before"
        source "$1" </dev/null >"$2/stdout" 2>"$2/stderr"
        rc=$?
        state >"$2/after"
        set +e +u +o pipefail
        ((rc == 0)) || echo "sourcing it returns $rc"
        declare -F main >/dev/null || echo "sourcing it leaves main() undefined"
        # sort and comm both use byte order, so comm sees its input as sorted.
        changed=$(LC_ALL=C comm -13 <(LC_ALL=C sort "$2/before") <(LC_ALL=C sort "$2/after") \
            | tr -s "[:space:]" " ")
        [[ -z $changed ]] || echo "sourcing it changes the caller'"'"'s shell: $changed"
        echo END' _ "$path" "$out")
    if [[ $result == *END ]]; then
        result=${result%END}
        [[ -z ${result//$'\n'/} ]] || printf '%s' "$result"
    else
        echo "sourcing it exits the shell"
    fi
    [[ ! -s $out/stdout && ! -s $out/stderr ]] \
        || echo "sourcing it prints: $(cat -- "$out/stdout" "$out/stderr" | head -c 60 | tr '\n' ' ')"
    created=$(find "$sandbox" -mindepth 1 -maxdepth 1 -printf '%f ' | head -c 80)
    [[ -z $created ]] || echo "sourcing it creates files: $created"
    rm -rf -- "$sandbox" "$out"
    return 0
}
if ! command -v shfmt >/dev/null 2>&1; then
    if $REQUIRE_DEPS; then
        no "every tool is grouped, guarded and loadable" "shfmt is not installed; these rules need its syntax tree"
    else
        skip "every tool is grouped, guarded and loadable" "shfmt is not installed; these rules need its syntax tree"
    fi
else
    conforming=0; nonconforming=()
    while IFS= read -r f; do
        why=$(conformance "$f")
        if [[ -z $why ]]; then
            conforming=$((conforming+1))
        else
            nonconforming+=("$f (${why//$'\n'/; })")
        fi
    done < <(git ls-files '*.sh' | grep -vE '^(lib|tests/lib)/' | while read -r f; do
                 [[ -f $f ]] && echo "$f"; done)
    if ((${#nonconforming[@]} == 0)); then
        ok "every tool is grouped, guarded and loadable ($conforming of $conforming)"
    else
        no "every tool is grouped, guarded and loadable" "nonconforming: ${nonconforming[*]}"
    fi

    # The check itself: each sample breaks one rule, and must be rejected for
    # that rule; the first breaks none.
    samples=$(mktemp -d)
    sample() { local name=$1; shift; printf '%s\n' '#!/usr/bin/env bash' "$@" > "$samples/$name.sh"; }
    # The samples are script text: their $ is for the sample, not for here.
    # shellcheck disable=SC2016
    guard=('if [[ ${BASH_SOURCE[0]} == "$0" ]]; then' '    main "$@"' '    exit $?' 'fi')
    sample conforming '{' 'VERSION="1.0.0"' 'helper() { :; }' 'main() { echo ran; }' "${guard[@]}" \
        '} # end pre-parsed script group'
    sample no_group 'main() { echo ran; }' "${guard[@]}"
    sample group_closed_before_main '{' 'VERSION=1' '}' 'main() { echo ran; }' '{' "${guard[@]}" '}'
    # shellcheck disable=SC2016
    sample guard_in_comment '{' 'main() { echo ran; }' '# if [[ ${BASH_SOURCE[0]} == "$0" ]]; then' \
        'main "$@"' 'exit $?' '# fi' '}'
    sample second_call '{' 'main() { echo ran; }' 'main "$@"' "${guard[@]}" '}'
    sample second_call_on_a_line '{' 'main() { echo ran; }' 'true; main "$@"' "${guard[@]}" '}'
    # shellcheck disable=SC2016
    sample quoted_call '{' 'helper() { "main" "$@"; }' 'main() { echo ran; }' "${guard[@]}" '}'
    sample escaped_call '{' 'helper() { \main; }' 'main() { echo ran; }' "${guard[@]}" '}'
    sample eval_call '{' 'helper() { eval main; }' 'main() { echo ran; }' "${guard[@]}" '}'
    sample code_after_group '{' 'main() { echo ran; }' "${guard[@]}" '}' 'echo after'
    # shellcheck disable=SC2016
    sample command_substitution '{' 'DIR=$(pwd)' 'main() { echo ran; }' "${guard[@]}" '}'
    sample exits_when_sourced '{' 'exit 1' 'main() { echo ran; }' "${guard[@]}" '}'
    sample sets_options '{' 'set -euo pipefail' 'main() { echo ran; }' "${guard[@]}" '}'
    sample prints_when_sourced '{' 'echo hello' 'main() { echo ran; }' "${guard[@]}" '}'
    declare -A rule=(
        [no_group]="defines main() outside an outer { group"
        [group_closed_before_main]="defines main() outside an outer { group"
        [guard_in_comment]="does not end the outer group with the guard"
        [second_call]="calls main 2 times"
        [second_call_on_a_line]="calls main 2 times"
        [quoted_call]="calls main 2 times"
        [escaped_call]="calls main 2 times"
        [eval_call]="calls main 2 times"
        [code_after_group]="runs code after the outer group"
        [command_substitution]="runs 'DIR=\$(pwd)' outside main()"
        [exits_when_sourced]="sourcing it exits the shell"
        [sets_options]="sourcing it changes the caller's shell: errexit on"
        [prints_when_sourced]="sourcing it prints: hello"
    )
    is "the check accepts a conforming tool" "" "$(conformance "$samples/conforming.sh")"
    for name in no_group group_closed_before_main guard_in_comment second_call second_call_on_a_line \
                quoted_call escaped_call eval_call \
                code_after_group command_substitution exits_when_sourced sets_options prints_when_sourced; do
        why=$(conformance "$samples/$name.sh")
        if [[ $why == *"${rule[$name]}"* ]]; then
            ok "the check rejects $name"
        else
            no "the check rejects $name" "expected '${rule[$name]}', got '${why//$'\n'/; }'"
        fi
    done
    rm -rf -- "$samples"
fi

printf '\nSummary\n  passed  %d\n  failed  %d\n  skipped %d\n' "$PASS" "$FAIL" "$SKIP"
if ((FAIL)); then printf '\n%d failure(s):\n' "$FAIL"; printf '  - %s\n' "${FAILURES[@]}"; exit 1; fi
printf '\nAll unit tests passed.\n'
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group
