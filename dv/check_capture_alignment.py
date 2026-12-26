#!/usr/bin/env python3
"""Compare a derived DV against the capture AVI it came from, frame by frame.

A trimmed DV should be a contiguous run of the capture's frames: the mapping
from DV frame to AVI frame should be one fixed offset from beginning to end. If
that offset CHANGES, frames were added or removed inside the file, and every
chapter mark after the change is displaced by the accumulated difference.

What this tool proves, and what it does not
-------------------------------------------
The default two-point check measures the offset near the start and near the
end. That bounds NET displacement, which is what actually moves chapter marks,
and it is the right screen for chapter risk.

It is NOT frame-integrity certification. Equal numbers of dropped and
duplicated frames between two checkpoints cancel out and are invisible to it.
--checkpoints narrows the windows in which such a cancellation could hide, and
--full bisects those windows to name the transitions it can find -- but neither
removes the doubt, because bisection never subdivides an interval whose
endpoints agree. Only --exhaustive, which compares every frame in one pass over
both files, can state that no differences remain.

Why matching is done on video blocks only
-----------------------------------------
A DV frame carries picture, audio and metadata in interleaved DIF blocks.
Conversion from AVI rewrites the audio and metadata blocks on every tape
observed, including tapes with no frame loss at all, so whole-frame hashes
never match and cannot be used. The picture blocks are copied verbatim, so
hashing those alone identifies a frame exactly. Because that difference is
universal it is evidence of nothing by itself -- it is not a defect marker.

Inconclusive is a real verdict
------------------------------
A checkpoint landing on a damaged frame, on a static picture, or anywhere the
sample is not distinctive can fail to match, or match in several places. That
is not a stable offset and must not be reported as one. Such checkpoints are
retried at nearby frames, and a checkpoint that never resolves is reported as
inconclusive.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import shutil
import subprocess
import tempfile
import sys

__version__ = "1.0.0"

REQUIRED_TOOLS = ("ffmpeg", "ffprobe")

# DIF layout: 150 blocks of 80 bytes per sequence; within a sequence block 0 is
# the header, 1-2 subcode, 3-5 VAUX, and audio occupies every 16th block from
# 6. Everything else is picture.
BLOCK_BYTES = 150 * 80
NTSC_FRAME_BYTES = 120000        # 10 sequences
PAL_FRAME_BYTES = 144000         # 12 sequences

DEFAULT_SPAN = 400               # frames searched either side of the guess
RETRY_STEPS = (0, 97, -97, 211, -211, 401)   # nudges for an unresolved checkpoint


def die(message):
    sys.exit(f"[ERROR] {message}")


def usage_error(message):
    """A bad option combination is a usage error: exit 2, like argparse's own."""
    print(f"[ERROR] {message}", file=sys.stderr)
    print(f"Try '{os.path.basename(__file__)} --help' for more information.",
          file=sys.stderr)
    raise SystemExit(2)


def non_negative(text):
    """argparse type: an integer >= 0, rejected at parse time (exit 2)."""
    value = int(text)
    if value < 0:
        raise argparse.ArgumentTypeError(f"must be zero or greater, got {value}")
    return value


def positive(text):
    value = int(text)
    if value < 1:
        raise argparse.ArgumentTypeError(f"must be 1 or greater, got {value}")
    return value


def video_block_indices(frame_bytes):
    return [b for b in range(frame_bytes // 80)
            if (b % 150) >= 6 and ((b % 150) - 6) % 16 != 0]


def video_hash(frame, blocks):
    digest = hashlib.sha256()
    for b in blocks:
        digest.update(frame[b * 80:(b + 1) * 80])
    return digest.digest()


def probe(path, entries, stream=None):
    command = ["ffprobe", "-v", "error"]
    if stream:
        command += ["-select_streams", stream]
    command += ["-show_entries", entries, "-of", "default=nw=1:nk=1", path]
    return subprocess.run(command, stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL, text=True).stdout.strip()


def frame_rate(path):
    text = probe(path, "stream=r_frame_rate", "v:0")
    if "/" in text:
        num, den = text.split("/")
        if int(den):
            return int(num), int(den)
    die(f"could not read a frame rate from {path}")


def avi_frame_count(path):
    text = probe(path, "stream=nb_frames", "v:0")
    try:
        return int(text)
    except ValueError:
        die(f"could not read a frame count from {path}")


def dv_frame(path, index, frame_bytes):
    with open(path, "rb") as handle:
        handle.seek(index * frame_bytes)
        data = handle.read(frame_bytes)
    return data if len(data) == frame_bytes else None


def avi_window(path, start, count, fps, frame_bytes):
    """`count` raw DV frames beginning at AVI frame index `start`."""
    out = subprocess.run(
        ["ffmpeg", "-hide_banner", "-nostdin", "-v", "error",
         "-ss", f"{start / fps:.6f}", "-i", path, "-map", "0:v:0",
         "-frames:v", str(count), "-c", "copy", "-f", "rawvideo", "-"],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if out.returncode != 0:
        detail = out.stderr.decode("utf-8", "replace").strip().splitlines()
        die(f"ffmpeg failed reading {path} at frame {start}: "
            f"{detail[-1] if detail else 'no message'}")
    data = out.stdout
    return [data[i * frame_bytes:(i + 1) * frame_bytes]
            for i in range(len(data) // frame_bytes)]


def seek_is_exact(path, total_frames, fps, frame_bytes, blocks):
    """Two overlapping reads must label the same picture with the same index.

    Frame indices here are derived from a timestamp seek. If that seek were
    inaccurate or inconsistent, every offset this tool reports would be an
    artefact of the seek rather than a property of the files, so it is checked
    rather than assumed.

    The window is sized to the file so that a short capture is still verified
    rather than failing the check for want of frames.
    """
    window = min(120, total_frames)
    if window < 8:
        return False
    half = window // 2
    start = min(500, max(0, total_frames - window))
    low = avi_window(path, start, window, fps, frame_bytes)
    high = avi_window(path, start + half, window - half, fps, frame_bytes)
    if len(low) < window or len(high) < window - half:
        return False
    compared = min(20, window - half)
    return all(video_hash(low[half + i], blocks) == video_hash(high[i], blocks)
               for i in range(compared))


def match_offset(avi, dv, dv_index, guess, span, fps, frame_bytes, blocks,
                 lower=0, upper=None):
    """Locate `dv_index` in the AVI. Returns (offset, candidates, avi_index).

    `lower`/`upper` bound the search to a declared segment. Without them the
    window can reach into material belonging to another derivative, where a
    repeated picture could make the checkpoint ambiguous or resolve it outside
    the range the caller declared.
    """
    frame = dv_frame(dv, dv_index, frame_bytes)
    if frame is None:
        return None, 0, None
    target = video_hash(frame, blocks)
    start = max(lower, dv_index + guess - span)
    count = span * 2 if upper is None else min(span * 2, upper - start)
    if count <= 0:
        return None, 0, None
    found = [start + i for i, candidate in
             enumerate(avi_window(avi, start, count, fps, frame_bytes))
             if video_hash(candidate, blocks) == target
             and (upper is None or start + i < upper)]
    if len(found) != 1:
        # Zero means the frame is absent or damaged differently in the two
        # files; more than one means the picture repeats and cannot identify a
        # position. Neither is a usable checkpoint.
        return None, len(found), None
    return found[0] - dv_index, 1, found[0]


def checkpoint(avi, dv, dv_index, guess, span, fps, frame_bytes, blocks, dv_frames,
               lower=0, upper=None):
    """A checkpoint, retried at nearby frames when the sample is unusable.

    Every attempt is retained. A checkpoint that failed because the picture
    repeats (several candidate matches) is a different fact from one that
    failed because the frame is absent or damaged (no match at all), and
    collapsing both to "0 candidates" would misreport an ambiguous region as a
    missing one.
    """
    attempts = []
    for step in RETRY_STEPS:
        index = dv_index + step
        if not 0 <= index < dv_frames:
            continue
        offset, candidates, avi_index = match_offset(
            avi, dv, index, guess, span, fps, frame_bytes, blocks, lower, upper)
        attempts.append(dict(dv_frame=index, nudged=step, candidates=candidates))
        if offset is not None:
            return dict(dv_frame=index, avi_frame=avi_index, offset=offset,
                        candidates=candidates, nudged=step, attempts=attempts)
    return dict(dv_frame=dv_index, avi_frame=None, offset=None,
                candidates=None, nudged=None, attempts=attempts)


def find_transitions(avi, dv, low, high, fps, frame_bytes, blocks, dv_frames, span,
                     lower=0, upper=None):
    """Offset changes between two checkpoints, found by bisection.

    KNOWN LIMITATION: an interval whose endpoints share an offset is not
    subdivided, because bisection has nothing to chase. A drop followed by a
    duplication restores the original offset, so such a pair is invisible here
    exactly as it is to the checkpoint screen. This mode narrows and locates
    transitions; it does not certify their absence. Only --exhaustive does.
    """
    transitions = []
    pending = [(low, high)]
    while pending:
        (lo_frame, lo_off), (hi_frame, hi_off) = pending.pop()
        if lo_off == hi_off or hi_frame - lo_frame <= 1:
            if lo_off != hi_off:
                transitions.append(dict(dv_frame=hi_frame, from_offset=lo_off,
                                        to_offset=hi_off,
                                        avi_frames_absent=list(range(
                                            lo_frame + lo_off + 1,
                                            hi_frame + hi_off))))
            continue
        mid = (lo_frame + hi_frame) // 2
        point = checkpoint(avi, dv, mid, lo_off, span, fps, frame_bytes, blocks,
                           dv_frames, lower, upper)
        if point["offset"] is None:
            transitions.append(dict(dv_frame=mid, from_offset=lo_off,
                                    to_offset=hi_off, avi_frames_absent=None,
                                    note="unresolved checkpoint; range not narrowed"))
            continue
        pending.append(((lo_frame, lo_off), (point["dv_frame"], point["offset"])))
        pending.append(((point["dv_frame"], point["offset"]), (hi_frame, hi_off)))
    return sorted(transitions, key=lambda t: t["dv_frame"])


def exhaustive_scan(avi, dv, fps, frame_bytes, blocks, dv_frames, lookahead,
                    expected_avi_frames, capture_start=0, segment_frames=None):
    """Walk both files in lockstep, comparing every frame.

    This inspects every DV frame rather than inferring from sampled offsets, so
    a drop cancelled by a duplication is seen as the two events it is.

    It still cannot prove frame identity. Matching is by picture-block hash,
    because the audio and metadata blocks are rewritten by conversion on every
    tape, so a frame is only ever identified by what it looks like. Wherever a
    picture is not unique in the capture, ordinal identity is not established:
    dropping one occurrence and repeating another yields the same hash sequence
    and the same frame count, and is invisible here.

    The measure of that is therefore global -- how many pictures recur anywhere
    in the capture, and across how many frames -- not merely how many frames
    equal their immediate predecessor. Adjacency is the likeliest case but not
    the only one: two separated occurrences of the same picture, or a repeated
    multi-frame sequence, are equally ambiguous. Consecutive runs are counted
    as well, but only as supporting detail on where a cancellation would most
    plausibly sit; the certification scope is decided by the recurrence
    population.

    Every frame the capture yields is accounted for, including the tail drained
    after the DV ends, and the total is returned so the caller can confirm the
    whole declared capture was actually read. A short read invalidates both the
    alignment and the recurrence population, since neither was measured over
    the whole file.

    The AVI is streamed once from the beginning and never seeked, so this mode
    does not depend on timestamp seeking being accurate.
    """
    stderr = tempfile.TemporaryFile()
    process = subprocess.Popen(
        ["ffmpeg", "-hide_banner", "-nostdin", "-v", "error", "-i", avi,
         "-map", "0:v:0", "-c", "copy", "-f", "rawvideo", "-"],
        stdout=subprocess.PIPE, stderr=stderr)
    events = []
    buffer = []          # (avi_index, hash) not yet consumed
    recent = []          # (avi_index, hash) already consumed, most recent last
    avi_index = 0
    previous = None
    inside_run = False   # explicit state: the buffer empties every frame, so
    consecutive_runs = 0 # it cannot be used to tell one run from the next
    seen = {}            # picture hash -> how many capture frames share it
    differs_in_a_row = 0 # a substitution is one frame; a run of them is a lost walk
    max_differs = max(8, lookahead // 16)

    def register(digest):
        """Account one capture frame for the ambiguity measures."""
        nonlocal previous, inside_run, consecutive_runs
        seen[digest] = seen.get(digest, 0) + 1
        if digest == previous:
            if not inside_run:
                consecutive_runs += 1
                inside_run = True
        else:
            inside_run = False
        previous = digest

    segment_end = None if segment_frames is None else capture_start + segment_frames

    def fill(count):
        nonlocal avi_index
        while len(buffer) < count:
            # A declared segment ends where it ends: material after it belongs
            # to another derivative and must not enter the alignment, the tail,
            # or the uniqueness population.
            if segment_end is not None and avi_index >= segment_end:
                return False
            data = process.stdout.read(frame_bytes)
            if not data or len(data) < frame_bytes:
                return False
            digest = video_hash(data, blocks)
            register(digest)
            buffer.append((avi_index, digest))
            avi_index += 1
        return True

    try:
        # A DV split from a combined capture begins partway into it. The frames
        # before that belong to another derivative, so they are read past --
        # still without seeking -- and kept out of both the alignment and the
        # uniqueness population, which describe this segment only.
        for _ in range(capture_start):
            data = process.stdout.read(frame_bytes)
            if not data or len(data) < frame_bytes:
                break
            avi_index += 1

        with open(dv, "rb") as handle:
            dv_index = 0
            while dv_index < dv_frames:
                frame = handle.read(frame_bytes)
                if len(frame) < frame_bytes:
                    break
                target = video_hash(frame, blocks)
                if not fill(1):
                    events.append(dict(dv_frame=dv_index, kind="capture-exhausted"))
                    break
                if buffer[0][1] == target:
                    recent.append(buffer.pop(0))
                    del recent[:-lookahead]
                    differs_in_a_row = 0
                    dv_index += 1
                    continue
                fill(lookahead)
                found = next((i for i, (_, h) in enumerate(buffer) if h == target), None)
                if found is None:
                    back = next((i for i, (_, h) in reversed(list(enumerate(recent)))
                                 if h == target), None)
                    if back is not None:
                        events.append(dict(dv_frame=dv_index, kind="duplicated-in-dv",
                                           repeats_avi_frame=recent[back][0]))
                        dv_index += 1
                        continue
                    # Found neither ahead nor behind: the likeliest reading is
                    # that this frame's content was replaced in place -- a
                    # repaired dropout, for instance -- rather than that the
                    # timeline moved. So consume the capture frame alongside it
                    # and stay in step. Advancing the DV alone would desynchronise
                    # the walk and report the very next frame as a loss.
                    events.append(dict(dv_frame=dv_index, avi_frame=buffer[0][0],
                                       kind="frame-differs",
                                       note="picture differs from the capture at "
                                            "the same position"))
                    recent.append(buffer.pop(0))
                    del recent[:-lookahead]
                    differs_in_a_row += 1
                    dv_index += 1
                    if differs_in_a_row > max_differs:
                        events.append(dict(dv_frame=dv_index, kind="alignment-lost",
                                           note=f"{differs_in_a_row} consecutive "
                                                "differing frames; the walk can no "
                                                "longer be trusted to be in step"))
                        break
                    continue
                events.append(dict(dv_frame=dv_index, kind="capture-frames-absent",
                                   avi_frames_absent=[buffer[i][0] for i in range(found)]))
                recent.extend(buffer[:found + 1])
                del recent[:-lookahead]
                del buffer[:found + 1]
                dv_index += 1

            # Drain the rest of the capture rather than abandoning the pipe.
            # It counts the tail trim exactly, and it lets ffmpeg finish so its
            # exit status means something instead of being an EPIPE artefact of
            # our closing the pipe early.
            tail = len(buffer)
            while True:
                data = process.stdout.read(frame_bytes)
                if not data or len(data) < frame_bytes:
                    break
                avi_index += 1
                if segment_end is None or avi_index <= segment_end:
                    # Hashed, not merely counted: the uniqueness measure has to
                    # cover the whole of what is being audited, tail included.
                    register(video_hash(data, blocks))
                    tail += 1
                # Frames past a declared segment are still read, so ffmpeg
                # finishes and the declared length can be checked, but they are
                # not measured: they are not part of this derivative.
    finally:
        process.stdout.close()
        process.wait()

    # stderr is a file, not a pipe: a capture that emits a flood of decoder
    # warnings cannot fill a pipe buffer and deadlock the reader.
    stderr.seek(0)
    message = stderr.read().decode("utf-8", "replace").strip().splitlines()
    stderr.close()
    if process.returncode != 0:
        die(f"ffmpeg failed streaming {avi} (exit {process.returncode}): "
            f"{message[-1] if message else 'no message'}")

    head_trim = 0
    if events and events[0]["dv_frame"] == 0 and events[0]["kind"] == "capture-frames-absent":
        head_trim = len(events[0]["avi_frames_absent"])
        events = events[1:]
    # Ordinal identity rests on each capture frame being distinguishable from
    # every other, not merely from its neighbour: two separated occurrences of
    # the same picture, or a repeated multi-frame sequence, leave the walk just
    # as unable to say which frame it matched.
    repeated_pictures = sum(1 for count in seen.values() if count > 1)
    repeated_frames = sum(count for count in seen.values() if count > 1)
    return dict(events=events, head_trim=head_trim, tail_trim=tail,
                streamed_frames=avi_index, expected_frames=expected_avi_frames,
                segment_start=capture_start, segment_frames=segment_frames,
                consecutive_runs=consecutive_runs,
                repeated_pictures=repeated_pictures,
                repeated_frames=repeated_frames)


def load_manifest(path):
    """Provenance for files whose relationship to a capture is not one-to-one.

    Pairing by filename stem is safe but blind: it cannot tell a recapture with
    no comparable ancestor from a derivative that simply sits under another
    name, and it has no way to express a segment of a combined capture or a
    frame repaired from a different source. Those facts are provenance, so they
    are declared rather than guessed. Nothing here is inferred from filenames:
    stripping a suffix to force a pairing is precisely how invalid comparisons
    get made.

    {"<dv basename>": {"excluded": "why"}}                        not applicable
    {"<dv basename>": {"capture": "path",                         explicit pairing
                       "capture_start": N,                        segment offset
                       "capture_frames": N,                       segment length
                       "expected_substitutions": [                declared repairs
                           {"dv_frame": N, "note": "..."}]}}

    "capture_frames" is required whenever material after the segment belongs to
    another derivative: it is what keeps that material out of the alignment,
    the tail and the uniqueness population.
    """
    def reject(problem):
        # Exit 2 throughout: a manifest is command-line input, so anything wrong
        # with it is a usage error rather than a measurement that failed.
        print(f"[ERROR] {path}: {problem}", file=sys.stderr)
        raise SystemExit(2)

    try:
        with open(path, encoding="utf-8") as handle:
            data = json.load(handle)
    except OSError as exc:
        reject(f"cannot be read: {exc.strerror or exc}")
    except json.JSONDecodeError as exc:
        reject(f"is not valid JSON: {exc.msg} at line {exc.lineno} column {exc.colno}")
    if not isinstance(data, dict):
        reject("manifest must be an object keyed by DV filename")
    def bad(name, problem):
        reject(f"entry for {name}: {problem}")

    for name, entry in data.items():
        if not isinstance(entry, dict):
            bad(name, "must be an object")
        unknown = set(entry) - {"excluded", "capture", "capture_start",
                                "capture_frames", "expected_substitutions"}
        if unknown:
            bad(name, f"unknown key(s): {', '.join(sorted(unknown))}")
        if "excluded" in entry:
            if not isinstance(entry["excluded"], str) or not entry["excluded"].strip():
                bad(name, "'excluded' must be a non-empty reason")
            if set(entry) - {"excluded"}:
                bad(name, "'excluded' cannot be combined with pairing keys; a file "
                          "is either out of scope or compared, not both")
            continue
        if "capture" in entry and not (isinstance(entry["capture"], str)
                                       and entry["capture"].strip()):
            bad(name, "'capture' must be a path")
        for key in ("capture_start", "capture_frames"):
            if key in entry:
                value = entry[key]
                if isinstance(value, bool) or not isinstance(value, int):
                    bad(name, f"'{key}' must be an integer")
                if value < 0 or (key == "capture_frames" and value == 0):
                    bad(name, f"'{key}' must be {'positive' if key == 'capture_frames' else 'zero or greater'}")
        subs = entry.get("expected_substitutions", [])
        if not isinstance(subs, list):
            bad(name, "'expected_substitutions' must be a list")
        frames = []
        for item in subs:
            if not isinstance(item, dict) or "dv_frame" not in item:
                bad(name, "each substitution needs a 'dv_frame'")
            frame = item["dv_frame"]
            if isinstance(frame, bool) or not isinstance(frame, int) or frame < 0:
                bad(name, f"substitution dv_frame {frame!r} must be a frame number")
            frames.append(frame)
        if len(frames) != len(set(frames)):
            bad(name, "the same dv_frame is declared more than once")
    return data


def resolve_capture(dv, args, manifest):
    """(capture path, segment start, segment length, expected substitutions,
    exclusion reason). Length is None when the derivative runs to the end of
    the capture."""
    entry = manifest.get(os.path.basename(dv), {})
    if entry.get("excluded"):
        return None, 0, None, [], entry["excluded"]
    if args.capture:
        capture = args.capture
    elif entry.get("capture"):
        capture = entry["capture"]
        if not os.path.isabs(capture) and args.manifest:
            capture = os.path.join(os.path.dirname(os.path.abspath(args.manifest)),
                                   capture)
    elif args.capture_dir:
        stem = os.path.splitext(os.path.basename(dv))[0]
        capture = os.path.join(args.capture_dir, stem + ".avi")
    else:
        return None, 0, None, [], None
    start = args.capture_start or entry.get("capture_start", 0)
    length = args.capture_frames or entry.get("capture_frames")
    expected = [e["dv_frame"] for e in entry.get("expected_substitutions", [])]
    return capture, start, length, expected, None


def audit(dv, avi, args, capture_start=0, segment_frames=None,
          expected_substitutions=()):
    record = dict(dv=os.path.abspath(dv), avi=os.path.abspath(avi))

    num, den = frame_rate(dv)
    fps = num / den
    frame_bytes = NTSC_FRAME_BYTES if abs(fps - 30000 / 1001) < 0.01 else PAL_FRAME_BYTES
    size = os.path.getsize(dv)
    if size % frame_bytes:
        record.update(classification="inconclusive",
                      note=f"DV size {size} is not a whole number of "
                           f"{frame_bytes}-byte frames")
        return record
    dv_frames = size // frame_bytes
    blocks = video_block_indices(frame_bytes)
    record.update(fps=fps, frame_bytes=frame_bytes, dv_frames=dv_frames,
                  avi_frames=avi_frame_count(avi), video_blocks_hashed=len(blocks))
    if capture_start or segment_frames:
        # Recorded for every mode, not just the exhaustive one: the range that
        # was tested is part of the evidence.
        record.update(segment_start=capture_start, segment_frames=segment_frames)

    # Exhaustive mode streams the capture from its beginning and never seeks,
    # so it must not sit behind a seek-consistency gate. A file whose seeking
    # is unreliable is exactly the case where this is the only mode that can
    # still answer.
    if args.exhaustive:
        scan = exhaustive_scan(avi, dv, fps, frame_bytes, blocks, dv_frames,
                               args.lookahead, record["avi_frames"], capture_start,
                               segment_frames)
        events = scan["events"]
        absent = sum(len(e.get("avi_frames_absent", [])) for e in events)
        duplicated = [e for e in events if e["kind"] == "duplicated-in-dv"]
        differs = [e for e in events if e["kind"] == "frame-differs"]
        # A repair declared in the provenance record is expected: it is a known
        # substitution, not evidence that the timeline moved.
        declared = set(expected_substitutions)
        expected_seen = [e for e in differs if e["dv_frame"] in declared]
        unexpected = [e for e in differs if e["dv_frame"] not in declared]
        missing_repairs = sorted(declared - {e["dv_frame"] for e in differs})
        for event in expected_seen:
            event["expected"] = True
        # A substitution is a resolved position: the walk stayed in step and
        # knows which capture frame it corresponds to. Only a walk that lost
        # step, or ran out of capture, leaves the alignment unestablished.
        unmatched = [e for e in events
                     if e["kind"] in ("alignment-lost", "capture-exhausted", "unmatched")]
        record.update(events=events, scan="exhaustive", capture_frames_absent=absent,
                      frames_duplicated_in_dv=len(duplicated),
                      frames_differing=len(differs),
                      expected_substitutions_verified=len(expected_seen),
                      expected_substitutions_missing=missing_repairs,
                      unexpected_substitutions=len(unexpected),
                      head_trim=scan["head_trim"], tail_trim=scan["tail_trim"],
                      consecutive_runs=scan["consecutive_runs"],
                      repeated_pictures=scan["repeated_pictures"],
                      repeated_frames=scan["repeated_frames"])
        # Reaching EOF is not the same as having read the whole capture. A
        # truncated file whose remaining frames all fell inside what looks like
        # the tail trim would otherwise pass as stable, with an understated tail
        # and uniqueness measured over only the frames that arrived.
        short_read = scan["streamed_frames"] != record["avi_frames"]
        record.update(streamed_frames=scan["streamed_frames"])
        if short_read:
            record["classification"] = "inconclusive"
            record["note"] = (f"streamed {scan['streamed_frames']} capture frame(s) "
                              f"but the AVI declares {record['avi_frames']}; the "
                              f"capture was not read in full")
        elif unmatched:
            record["classification"] = "inconclusive"
            record["note"] = (f"{len(unmatched)} DV frame(s) could not be located "
                              f"in the capture")
        elif missing_repairs:
            # A declared repair that is not there means the record and the media
            # disagree, which is a finding in its own right.
            record["classification"] = "changed"
            record["note"] = ("declared repair(s) not observed at DV frame(s) "
                              + ", ".join(map(str, missing_repairs)))
        elif absent or duplicated or unexpected:
            record["classification"] = "changed"
        elif expected_seen:
            record["classification"] = "stable"
            record["note"] = (f"timeline stable; {len(expected_seen)} declared "
                              f"repair(s) verified in place")
        else:
            record["classification"] = "stable"
        # Certification describes a completed alignment. A walk that could not
        # locate every DV frame has not established anything to certify, so the
        # field is withheld rather than reporting a clean scope for a scan that
        # did not finish.
        if unmatched or short_read:
            pass          # nothing resolved to scope: the key is absent, not null
        elif not scan["repeated_frames"]:
            record["certification"] = (
                "complete: every capture frame is uniquely identified by its picture")
        else:
            record["certification"] = (
                f"limited: {scan['repeated_pictures']} picture(s) recur across "
                f"{scan['repeated_frames']} capture frame(s) "
                f"({scan['consecutive_runs']} consecutive run(s)); ordinal identity "
                f"is not established there, so a cancelled drop-and-duplicate "
                f"could hide")
        return record

    if not seek_is_exact(avi, record["avi_frames"], fps, frame_bytes, blocks):
        record.update(classification="inconclusive",
                      note="AVI timestamp seeking is not frame-consistent here, so "
                           "frame indices cannot be trusted")
        return record
    record["seek_verified"] = True

    # Clamped to the file rather than floored at a constant: a short capture
    # must still be auditable, and a margin past the midpoint is meaningless.
    margin = min(args.margin, max(0, dv_frames // 2 - 1))
    positions = [margin, dv_frames - 1 - margin]
    if args.checkpoints:
        step = (positions[1] - positions[0]) / (args.checkpoints + 1)
        positions = ([positions[0]]
                     + [round(positions[0] + step * (i + 1)) for i in range(args.checkpoints)]
                     + [positions[1]])

    # Offsets are absolute capture-frame indices, so a segment's expected
    # offset starts at its declared position in the combined capture. Without
    # this the sampled modes search around frame ~200 for a segment that begins
    # a hundred thousand frames in, and report inconclusive.
    guess = capture_start + args.guess
    # The same boundary the exhaustive walk enforces, applied to the sampled
    # search: a checkpoint must never resolve outside the declared segment.
    search_lower = capture_start
    search_upper = (capture_start + segment_frames) if segment_frames else None
    points = []
    for position in positions:
        point = checkpoint(avi, dv, position, guess, args.span, fps,
                           frame_bytes, blocks, dv_frames, search_lower, search_upper)
        points.append(point)
        if point["offset"] is not None:
            guess = point["offset"]
    record["checkpoints"] = points

    offsets = [p["offset"] for p in points if p["offset"] is not None]
    if len(offsets) < 2:
        record.update(classification="inconclusive",
                      note="fewer than two checkpoints resolved")
        return record

    record.update(start_offset=offsets[0], end_offset=offsets[-1],
                  offset_delta=offsets[-1] - offsets[0])
    # A requested checkpoint that never resolved leaves a region unmeasured, so
    # the run cannot be called stable on the strength of the others. "Changed"
    # still stands on its own evidence: a difference between two resolved
    # offsets is a positive finding regardless of what else failed.
    unresolved = [p["dv_frame"] for p in points if p["offset"] is None]
    if unresolved:
        record["unresolved_checkpoints"] = unresolved
    if len(set(offsets)) != 1:
        record["classification"] = "changed"
    elif unresolved:
        record["classification"] = "inconclusive"
        record["note"] = (f"{len(unresolved)} checkpoint(s) did not resolve, so the "
                          f"offset is unverified across part of the file")
    else:
        record["classification"] = "stable"

    # A sampled mode cannot see an in-place substitution at all, so a declared
    # repair goes unchecked. Saying "stable" would claim agreement between the
    # provenance record and the media that was never tested.
    if expected_substitutions and not args.exhaustive:
        record["expected_substitutions_unverified"] = len(expected_substitutions)
        if record["classification"] == "stable":
            record["classification"] = "inconclusive"
        record["note"] = (f"{len(expected_substitutions)} declared repair(s) were "
                          f"not verified: only --exhaustive inspects frame content")

    if args.full and record["classification"] != "inconclusive":
        resolved = [(p["dv_frame"], p["offset"]) for p in points if p["offset"] is not None]
        transitions = []
        for low, high in zip(resolved, resolved[1:]):
            transitions += find_transitions(avi, dv, low, high, fps, frame_bytes,
                                            blocks, dv_frames, args.span,
                                            search_lower, search_upper)
        record["transitions"] = transitions
        record["scan"] = "bisect"
        unresolved_bisect = [t for t in transitions if t.get("avi_frames_absent") is None]
        if unresolved_bisect:
            # A midpoint that would not resolve leaves a range unlocated, so the
            # transition list is incomplete and must not read as authoritative.
            record["classification"] = "inconclusive"
            record["note"] = (f"{len(unresolved_bisect)} range(s) could not be narrowed; "
                              f"the transition list is incomplete")
        elif transitions:
            record["classification"] = "changed"
    else:
        record["scan"] = f"{len(positions)}-point"
    return record


def describe(record):
    lines = [f"{os.path.basename(record['dv'])}"]
    if record.get("avi"):
        lines.append(f"    capture   {record['avi']}")
    if "dv_frames" in record:
        lines.append(f"    frames    DV {record['dv_frames']}   AVI {record['avi_frames']}"
                     f"   (difference {record['avi_frames'] - record['dv_frames']})")
    if record.get("segment_frames"):
        lines.append(f"    segment   capture frames {record['segment_start']}.."
                     f"{record['segment_start'] + record['segment_frames'] - 1}"
                     f"   (declared; later material excluded)")
    for point in record.get("checkpoints", []):
        if point["offset"] is None:
            tried = ", ".join(f"DV {a['dv_frame']}->{a['candidates']} match(es)"
                              for a in point.get("attempts", []))
            lines.append(f"    checkpoint DV {point['dv_frame']:>8}  UNRESOLVED "
                         f"[{tried or 'no attempts in range'}]")
        else:
            nudge = f", nudged {point['nudged']:+d}" if point["nudged"] else ""
            lines.append(f"    checkpoint DV {point['dv_frame']:>8} = AVI "
                         f"{point['avi_frame']:>8}   offset {point['offset']:+d}"
                         f"   (unique match{nudge})")
    if "head_trim" in record:
        lines.append(f"    trims     head {record['head_trim']}   tail {record['tail_trim']}"
                     f"   (expected; not counted as loss)")
    if "offset_delta" in record:
        lines.append(f"    offsets   start {record['start_offset']:+d}   "
                     f"end {record['end_offset']:+d}   delta {record['offset_delta']:+d}")
    for event in record.get("events", []):
        if event["kind"] == "capture-frames-absent":
            absent = event["avi_frames_absent"]
            detail = f"capture frame(s) {absent[0]}..{absent[-1]} absent"
        elif event["kind"] == "duplicated-in-dv":
            detail = f"repeats capture frame {event['repeats_avi_frame']}"
        elif event["kind"] == "frame-differs":
            detail = f"picture differs from capture frame {event['avi_frame']}"
            if event.get("expected"):
                detail += " (declared repair, verified)"
        else:
            detail = event.get("note", event["kind"])
        lines.append(f"    event     at DV frame {event['dv_frame']}: {detail}")
    for transition in record.get("transitions", []):
        absent = transition.get("avi_frames_absent")
        where = (f"AVI frame(s) {absent[0]}..{absent[-1]} absent from the DV"
                 if absent else transition.get("note", ""))
        lines.append(f"    change    at DV frame {transition['dv_frame']}: "
                     f"{transition['from_offset']:+d} -> {transition['to_offset']:+d}   {where}")
    lines.append(f"    verdict   {record['classification'].upper()}"
                 f"   ({record.get('scan', 'n/a')} scan)")
    if record.get("certification"):
        lines.append(f"    certified {record['certification']}")
    if record.get("note"):
        lines.append(f"    note      {record['note']}")
    return "\n".join(lines)


def parse_args(argv=None):
    parser = argparse.ArgumentParser(
        prog=os.path.basename(__file__),
        description="Compare a derived DV against its capture AVI, frame by frame.",
        epilog="A stable offset bounds NET displacement only; it does not exclude "
               "equal numbers of drops and duplications between checkpoints, and "
               "neither does --full. Use --checkpoints to narrow the windows, and "
               "--exhaustive when absence of differences has to be certified.")
    parser.add_argument("dv", nargs="+", help="DV file(s) to audit")
    parser.add_argument("--capture-dir", metavar="DIR",
                        help="directory holding the capture AVIs, paired by identical "
                             "filename stem. Deliberately exact: a suffix is never "
                             "stripped to force a pairing, because a recapture shares "
                             "no frames with the capture it replaces")
    parser.add_argument("--capture", metavar="FILE",
                        help="pair one DV with this capture explicitly, for a file "
                             "whose stem does not match")
    parser.add_argument("--capture-start", type=non_negative, default=0, metavar="N",
                        help="the DV begins at this frame of the capture, for a "
                             "segment split out of a combined capture")
    parser.add_argument("--capture-frames", type=positive, default=0, metavar="N",
                        help="the segment is this many capture frames long. Material "
                             "beyond it belongs to another derivative and is excluded "
                             "from the alignment, the tail and the uniqueness measure")
    parser.add_argument("--manifest", metavar="FILE",
                        help="JSON provenance for files that are not one-to-one "
                             "derivatives: exclusions, explicit pairings, segment "
                             "starts, and declared in-place repairs. See the README")
    parser.add_argument("--checkpoints", type=non_negative, default=0, metavar="N",
                        help="interior checkpoints in addition to start and end "
                             "(default: 0, i.e. a two-point screen)")
    parser.add_argument("--full", action="store_true",
                        help="locate offset changes by bisection between checkpoints. "
                             "Narrows and names transitions, but shares the "
                             "cancellation blind spot: an interval whose endpoints "
                             "share an offset is never subdivided")
    parser.add_argument("--exhaustive", action="store_true",
                        help="compare every frame in one sequential pass over both "
                             "files. The only mode that can certify no differences "
                             "remain; costs a full read of each file")
    parser.add_argument("--lookahead", type=positive, default=240, metavar="FRAMES",
                        help="with --exhaustive, how far ahead in the capture to "
                             "search when the two files fall out of step "
                             "(default: 240)")
    parser.add_argument("--span", type=positive, default=DEFAULT_SPAN, metavar="FRAMES",
                        help=f"frames searched either side of the expected position "
                             f"(default: {DEFAULT_SPAN})")
    parser.add_argument("--guess", type=int, default=200, metavar="FRAMES",
                        help="expected head trim, as a starting guess (default: 200)")
    parser.add_argument("--margin", type=non_negative, default=500, metavar="FRAMES",
                        help="how far inside each end to place the outer checkpoints")
    parser.add_argument("--json", action="store_true", help="emit records as JSON")
    parser.add_argument("-V", "--version", action="version",
                        version=f"{os.path.basename(__file__)} {__version__}")
    return parser.parse_args(argv)


def main(argv=None):
    args = parse_args(argv)
    missing = [c for c in REQUIRED_TOOLS if shutil.which(c) is None]
    if missing:
        die(f"not found: {', '.join(missing)} (sudo apt install ffmpeg)")
    if args.capture_dir and not os.path.isdir(args.capture_dir):
        die(f"capture directory not found: {args.capture_dir}")
    if not (args.capture_dir or args.capture or args.manifest):
        usage_error("one of --capture-dir, --capture or --manifest is required")
    # The one-off options describe one file. Applied across a batch they would
    # silently override each manifest entry's declared range, auditing several
    # segments against a range that belongs to only one of them -- with no
    # error to show for it.
    single = [name for name, given in (("--capture", args.capture),
                                       ("--capture-start", args.capture_start),
                                       ("--capture-frames", args.capture_frames))
              if given]
    if single and len(args.dv) > 1:
        usage_error(f"{', '.join(single)} "
                    f"{'describe' if len(single) > 1 else 'describes'} a single DV; "
                    f"declare ranges in a --manifest when auditing several")
    manifest = load_manifest(args.manifest) if args.manifest else {}

    records = []
    for dv in args.dv:
        if not os.path.isfile(dv):
            die(f"DV not found: {dv}")
        avi, start, length, expected, excluded = resolve_capture(dv, args, manifest)
        if excluded:
            # Declared as having no comparable ancestor. That is a fact about
            # the file, not a measurement that failed, so it is neither
            # inconclusive nor a reason for the run to report findings.
            record = dict(dv=os.path.abspath(dv), classification="not-applicable",
                          note=excluded)
        elif avi is None or not os.path.isfile(avi):
            record = dict(dv=os.path.abspath(dv), avi=avi,
                          classification="inconclusive",
                          note="no capture of this name; declare the pairing in a "
                               "manifest, or exclude the file, rather than renaming "
                               "to force a match")
        else:
            record = audit(dv, avi, args, start, length, expected)
        records.append(record)
        if not args.json:
            print(describe(record))
            print()

    if args.json:
        print(json.dumps(records, indent=2))
    counts = {}
    for record in records:
        counts[record["classification"]] = counts.get(record["classification"], 0) + 1
    if not args.json:
        print(", ".join(f"{v} {k}" for k, v in sorted(counts.items())))
    # "not-applicable" is a declared fact, so it never makes a run report findings.
    return 1 if counts.get("changed") or counts.get("inconclusive") else 0


if __name__ == "__main__":
    sys.exit(main())
