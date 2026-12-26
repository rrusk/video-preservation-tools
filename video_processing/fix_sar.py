#!/usr/bin/env python3
# fix_sar.py — Check and fix sample aspect ratio (SAR) metadata in processed video files.
# Edits the aspect metadata in place without re-encoding: an MKV's display size, or an
# MP4's pixel-aspect box together with its H.264 sequence header. Completes in seconds.

import filecmp
import subprocess
import sys
import os
from fractions import Fraction
import argparse
import json
import shutil
import math
import re
import shlex
import struct
import tempfile

__version__ = "1.0.0"


class MkvAspectUnknown(RuntimeError):
    """mkvmerge could not establish an MKV's display shape."""


def get_mkv_sar_from_mkvmerge(filepath):
    """
    The SAR of a Matroska file from mkvmerge -J: the video track's
    display_dimensions against its pixel_dimensions, as "num:den" in lowest
    terms, "1:1" when they are equal or no display size is recorded (Matroska
    then displays at the pixel size).

    ffprobe does not always report what mkvpropedit writes. With DisplayUnit=4
    ("unknown" in the Matroska spec), DisplayWidth/DisplayHeight set by
    mkvpropedit read as sample_aspect_ratio=N/A in ffprobe, while mkvmerge -J
    shows display_dimensions 1280x960 against pixel_dimensions 1440x960.

    Raises MkvAspectUnknown when mkvmerge is missing or fails, or reports no
    usable dimensions: a display size that could not be read is not evidence of
    square pixels.

    Cross-multiplies ((disp_w * pixel_h) / (disp_h * pixel_w)) rather than
    assuming only the width differs, so a DisplayHeight other than PixelHeight
    is handled too.
    """
    if not shutil.which("mkvmerge"):
        raise MkvAspectUnknown(
            "mkvmerge not found, so a display size ffprobe does not report cannot be "
            "read (sudo apt install mkvtoolnix)")
    try:
        result = subprocess.run(["mkvmerge", "-J", filepath], capture_output=True, text=True)
        info = json.loads(result.stdout) if result.returncode == 0 else None
    except (OSError, ValueError):
        info = None
    if not isinstance(info, dict):
        raise MkvAspectUnknown(f"mkvmerge could not read {filepath}")

    video_track = next((t for t in info.get("tracks", []) if t.get("type") == "video"), None)
    if video_track is None:
        raise MkvAspectUnknown(f"mkvmerge found no video track in {filepath}")

    props = video_track.get("properties", {})
    pixel_dims = props.get("pixel_dimensions")
    display_dims = props.get("display_dimensions") or pixel_dims
    try:
        pixel_w, pixel_h = (int(x) for x in pixel_dims.split("x"))
        disp_w, disp_h = (int(x) for x in display_dims.split("x"))
    except (AttributeError, ValueError):
        raise MkvAspectUnknown(f"mkvmerge reported no usable dimensions for {filepath}")
    if pixel_w <= 0 or pixel_h <= 0 or disp_w <= 0 or disp_h <= 0:
        raise MkvAspectUnknown(f"mkvmerge reported no usable dimensions for {filepath}")

    num = disp_w * pixel_h
    den = disp_h * pixel_w
    g = math.gcd(num, den)
    return f"{num // g}:{den // g}"


def get_stream_info(filepath):
    """
    Returns (width, height, sar, dar) from ffprobe.

    For .mkv files, mkvmerge's display dimensions determine SAR regardless of
    ffprobe's ratio. A square or non-square ratio can come from the H.264
    header while ffprobe ignores a different Matroska display size. An
    unreadable display size raises MkvAspectUnknown. DAR is derived from the
    effective SAR and picture dimensions, so the two reported ratios agree.
    """
    if not shutil.which("ffprobe"):
        print("[ERROR] Required command not found: ffprobe", file=sys.stderr)
        raise SystemExit(1)
    cmd = [
        "ffprobe", "-v", "error", "-select_streams", "v:0",
        "-show_entries", "stream=width,height,sample_aspect_ratio,display_aspect_ratio",
        "-print_format", "json", filepath
    ]
    result = subprocess.run(cmd, capture_output=True, text=True)
    if result.returncode != 0:
        raise RuntimeError(f"ffprobe failed on {filepath}:\n{result.stderr}")
    streams = json.loads(result.stdout).get("streams", [])
    if not streams:
        raise RuntimeError(f"No video streams found in {filepath}")
    s = streams[0]
    width = s.get("width")
    height = s.get("height")
    sar = s.get("sample_aspect_ratio", "N/A")
    dar = s.get("display_aspect_ratio", "N/A")

    if os.path.splitext(filepath)[1].lower() == ".mkv":
        sar = get_mkv_sar_from_mkvmerge(filepath)
        dar = ratio_text(Fraction(width, height) * Fraction(sar.replace(":", "/")))

    return (width, height, sar, dar)


# Common legacy video SAR reference:
#   NTSC 4:3  (VHS, Hi8, DV):      720x480  SAR 8:9   -> display 640x480
#   NTSC 16:9 (widescreen DV):     720x480  SAR 32:27 -> display 853x480
#   PAL 4:3   (PAL DV/Hi8):        720x576  SAR 16:15 -> display 768x576
#   PAL 16:9  (PAL widescreen DV): 720x576  SAR 64:45 -> display 1024x576
# After 2x upscale, pixel dimensions double but SAR stays the same.

def compute_display_width(pixel_width, sar_str):
    """Computes correct display width from pixel width and SAR string e.g. '8:9'."""
    try:
        sar_num, sar_den = map(int, sar_str.split(":"))
        return round(pixel_width * sar_num / sar_den)
    except Exception:
        return pixel_width

def achievable_sar(pixel_width, sar_str, ext):
    """The SAR the container can actually store, as a Fraction.

    Matroska records integer DisplayWidth/DisplayHeight rather than a rational
    SAR, so an exact ratio is only representable when pixel_width * num / den
    lands on a whole number. 320x240 at 8:9 rounds to a 284-pixel display
    width, which reads back as 71:80 -- correct to within half a pixel, but not
    equal to the requested string. Comparing the request against the string
    made the tool report "Fixed" on every run of an already-correct file, so a
    directory could never be confirmed clean.
    """
    try:
        num, den = map(int, sar_str.split(":"))
        if den == 0:
            return None
    except Exception:
        return None
    if ext == ".mkv":
        return Fraction(compute_display_width(pixel_width, sar_str), pixel_width)
    # MP4Box writes the pixel-aspect-ratio atom directly, so the exact ratio
    # survives and no rounding allowance is needed.
    return Fraction(num, den)


def parse_sar(sar_str):
    """ffprobe's 'N:M' SAR as a Fraction, or None if it is absent/unparseable."""
    try:
        num, den = map(int, str(sar_str).split(":"))
        return Fraction(num, den) if den else None
    except Exception:
        return None


def check_tool(tool, install_hint):
    """Returns True if tool is on PATH, otherwise prints a helpful error."""
    if shutil.which(tool):
        return True
    print(f"  ERROR: '{tool}' not found. Install with: {install_hint}")
    return False


# An MP4 records pixel aspect in two places: the pixel-aspect (pasp) box of the
# video track, and, for H.264, the sequence header inside the stream. Players
# disagree on which they read: Chrome uses only the box, Firefox only the
# header, mpv and VLC either. An MP4 is therefore correct only when both agree.

H264_SAMPLE_ENTRIES = (b"avc1", b"avc3")

# aspect_ratio_idc values 1-16 name fixed ratios (H.264 Table E-1); 255 means
# the ratio follows in sar_width and sar_height.
H264_SAR_TABLE = [None, (1, 1), (12, 11), (10, 11), (16, 11), (40, 33),
                  (24, 11), (20, 11), (32, 11), (80, 33), (18, 11),
                  (15, 11), (64, 33), (160, 99), (4, 3), (3, 2), (2, 1)]


def mp4_boxes(f, start, end, kind=None):
    """(type, payload start, payload end) for each box in [start, end), or only
    those of one type. Payloads are not read, so media data costs nothing."""
    pos = start
    while pos + 8 <= end:
        f.seek(pos)
        size, box_type = struct.unpack(">I4s", f.read(8))
        header = 8
        if size == 1:
            size = struct.unpack(">Q", f.read(8))[0]
            header = 16
        elif size == 0:
            size = end - pos
        if size < header or pos + size > end:
            raise RuntimeError("invalid MP4 box size")
        if kind is None or box_type == kind:
            yield box_type, pos + header, pos + size
        pos += size


def mp4_video_track(filepath):
    """(track ID, sample entry type, pixel-aspect box ratio or None) for the
    first video track, read from the file's own boxes.

    MP4Box -par addresses a track by its ID, which need not be 1. The box is
    read directly because ffprobe reports the H.264 header's ratio when the
    box is absent, which is the case Chrome shows at the wrong shape.
    """
    with open(filepath, "rb") as f:
        size = os.fstat(f.fileno()).st_size
        for _, moov, moov_end in mp4_boxes(f, 0, size, b"moov"):
            for _, trak, trak_end in mp4_boxes(f, moov, moov_end, b"trak"):
                track_id = None
                for _, a, _ in mp4_boxes(f, trak, trak_end, b"tkhd"):
                    f.seek(a)
                    version = f.read(1)[0]
                    f.seek(a + (20 if version == 1 else 12))
                    track_id = struct.unpack(">I", f.read(4))[0]
                for _, mdia, mdia_end in mp4_boxes(f, trak, trak_end, b"mdia"):
                    handler = None
                    for _, a, _ in mp4_boxes(f, mdia, mdia_end, b"hdlr"):
                        f.seek(a + 8)
                        handler = f.read(4)
                    if handler != b"vide" or not track_id:
                        continue
                    for _, minf, minf_end in mp4_boxes(f, mdia, mdia_end, b"minf"):
                        for _, stbl, stbl_end in mp4_boxes(f, minf, minf_end, b"stbl"):
                            for _, stsd, stsd_end in mp4_boxes(f, stbl, stbl_end, b"stsd"):
                                # The entry list follows version/flags and an entry count.
                                for entry, a, b in mp4_boxes(f, stsd + 8, stsd_end):
                                    pasp = None
                                    # A visual sample entry's fixed fields take 78 bytes.
                                    for _, pa, pb in mp4_boxes(f, a + 78, b, b"pasp"):
                                        if pb - pa >= 8:
                                            f.seek(pa)
                                            num, den = struct.unpack(">II", f.read(8))
                                            pasp = Fraction(num, den) if num and den else None
                                    return track_id, entry, pasp
    raise RuntimeError(f"No video track found in {filepath}")


def h264_header_sars(filepath):
    """The pixel aspect in every copy of the H.264 sequence header: the copies
    stored with the track, and every copy repeated anywhere in the video packets.
    Each value is a Fraction, or None where the header carries no ratio.

    Read with FFmpeg's trace_headers bitstream filter after filter_units has kept
    only the sequence headers, so the whole stream is read without tracing every
    picture: about 2 s for a 1 GB file. Copies can start part way through a file,
    for example where clips from different encoders were joined.
    """
    if not check_tool("ffmpeg", "sudo apt install ffmpeg"):
        raise RuntimeError("ffmpeg not available")
    result = subprocess.run(
        ["ffmpeg", "-nostdin", "-hide_banner", "-v", "trace", "-i", filepath,
         "-map", "0:v:0", "-c", "copy", "-bsf:v", "filter_units=pass_types=7,trace_headers",
         "-f", "null", "-"],
        capture_output=True, text=True)
    if result.returncode != 0:
        raise RuntimeError(f"ffmpeg could not read the H.264 header:\n{result.stderr[-2000:]}")
    stored, in_stream = [], []
    found, width = stored, None
    field = re.compile(r"\s(vui_parameters_present_flag|aspect_ratio_info_present_flag|"
                       r"aspect_ratio_idc|sar_width|sar_height)\s+\S+\s*=\s*(\d+)\s*$")
    for line in result.stderr.splitlines():
        if not line.startswith("[trace_headers @"):
            continue
        if "] Packet: " in line:
            found = in_stream
            continue
        match = field.search(line)
        if not match:
            continue
        name, value = match.group(1), int(match.group(2))
        if name in ("vui_parameters_present_flag", "aspect_ratio_info_present_flag") and value == 0:
            found.append(None)
        elif name == "aspect_ratio_idc" and value != 255:
            found.append(Fraction(*H264_SAR_TABLE[value]) if 0 < value < len(H264_SAR_TABLE) else None)
        elif name == "sar_width":
            width = value
        elif name == "sar_height":
            found.append(Fraction(width, value) if width and value else None)
            width = None
    if not stored and not in_stream:
        raise RuntimeError("no H.264 sequence header found")
    return stored, in_stream


def ratio_text(value):
    return f"{value.numerator}:{value.denominator}" if value else "unset"


def normalize_sar(text):
    """'W:H' in lowest terms, or ValueError. An H.264 header stores each term in
    16 bits, so a ratio is refused before anything is written when, even in
    lowest terms, a term exceeds 65535; MP4Box would set the box and leave the
    header without a ratio."""
    match = re.fullmatch(r"([1-9][0-9]*):([1-9][0-9]*)", str(text))
    if not match:
        raise ValueError("must be two positive integers in W:H form.")
    value = Fraction(int(match.group(1)), int(match.group(2)))
    if value.numerator > 65535 or value.denominator > 65535:
        raise ValueError(f"{value.numerator}:{value.denominator} cannot be stored in an H.264 "
                         "header: each term must be at most 65535 in lowest terms.")
    return ratio_text(value)


def mp4_aspect(filepath):
    """Where an MP4 records its pixel aspect, as a dict."""
    track_id, entry, pasp = mp4_video_track(filepath)
    h264 = entry in H264_SAMPLE_ENTRIES
    stored, in_stream = h264_header_sars(filepath) if h264 else ([], [])
    return {"track_id": track_id, "entry": entry.decode("latin-1"), "h264": h264,
            "pasp": pasp, "stored": stored, "in_stream": in_stream}


def ratio_counts(values):
    """'8:9' for one value, or '663 x 8:9, 2 x 1:1' for many, most common first."""
    counts = {}
    for v in values:
        counts[ratio_text(v)] = counts.get(ratio_text(v), 0) + 1
    if len(values) == 1:
        return next(iter(counts))
    return ", ".join(f"{n} x {text}" for text, n in sorted(counts.items(), key=lambda kv: -kv[1]))


def print_mp4_aspect(aspect):
    print(f"  MP4 tag     : {ratio_text(aspect['pasp'])}")
    if aspect["h264"]:
        text = ratio_counts(aspect["stored"]) if aspect["stored"] else "none stored"
        if aspect["in_stream"]:
            text += "; repeated in the video: " + ratio_counts(aspect["in_stream"])
        print(f"  H.264 header: {text}")
    else:
        print(f"  Stream header: not read for {aspect['entry']} video; only the MP4 tag is checked and set")


def mp4_aspect_matches(aspect, target):
    """True when every place the MP4 records its pixel aspect gives target.
    No tag at all means square pixels to every player tested."""
    square = Fraction(1)
    headers = aspect["stored"] + aspect["in_stream"]
    return ((aspect["pasp"] or square) == target
            and all((v or square) == target for v in headers))


def fix_sar(input_file, expected_sar, dry_run=False):
    """
    Checks the SAR of input_file. If it doesn't match expected_sar, writes it
    without re-encoding:
      MKV: mkvpropedit sets display-width/display-height in place.
      MP4: MP4Box -par sets the pixel-aspect box and, for H.264, rewrites the
           stored sequence header too, in a copy that replaces the original
           only once it reads the expected ratio everywhere. A file with other
           names (hard links) has the checked copy written into it instead, so
           every name gets the change. An MP4 counts as
           correct only when the box and every header copy agree; see
           mp4_aspect_matches().
    An H.264 stream that repeats its header inside the video packets, anywhere
    in the file, is refused before anything is written: MP4Box rewrites only
    the stored copy.
    """
    print(f"\nChecking: {input_file}")

    width, height, current_sar, current_dar = get_stream_info(input_file)
    ext = os.path.splitext(input_file)[1].lower()
    display_width = compute_display_width(width, expected_sar)
    sar_num, sar_den = expected_sar.split(":")

    print(f"  Resolution : {width}x{height}")
    print(f"  Current SAR: {current_sar}  |  Current DAR: {current_dar}")
    print(f"  Expected SAR: {expected_sar}  ->  display {display_width}x{height}")

    target = achievable_sar(width, expected_sar, ext)
    if ext == ".mp4":
        aspect = mp4_aspect(input_file)
        print_mp4_aspect(aspect)
        if mp4_aspect_matches(aspect, target):
            print("  ✅ SAR is already correct. No action needed.")
            return False
        if any((v or Fraction(1)) != target for v in aspect["in_stream"]):
            raise RuntimeError(
                "this H.264 stream repeats its sequence header inside the video, and "
                "MP4Box can rewrite only the stored copy, so it is not corrected in place. "
                "Rewrite every copy into a new file, then run fix_sar.py on that file:\n"
                f"  ffmpeg -i IN.mp4 -map 0 -c copy -bsf:v h264_metadata="
                f"sample_aspect_ratio={sar_num}/{sar_den} OUT.mp4")
        where = "the MP4 tag and the H.264 header" if aspect["h264"] else "the MP4 tag"
        print(f"  ⚠️  SAR mismatch: expected {expected_sar} in {where}")
    else:
        current = parse_sar(current_sar)
        if current is not None and target is not None and current == target:
            print("  ✅ SAR is already correct. No action needed.")
            return False
        if current is None and target == 1:
            print("  ✅ No SAR recorded, which plays as square pixels. No action needed.")
            return False
        if current_sar == expected_sar:
            print("  ✅ SAR is already correct. No action needed.")
            return False
        print(f"  ⚠️  SAR mismatch: has {current_sar}, expected {expected_sar}")

    if dry_run:
        where = ("the MP4 tag and the H.264 header" if ext == ".mp4" and aspect["h264"]
                 else f"the {ext} container")
        print(f"  [DRY RUN] Would apply SAR {expected_sar} (display {display_width}x{height}) to {where}.")
        return True

    if ext == ".mkv":
        if not check_tool("mkvpropedit", "sudo apt install mkvtoolnix"):
            raise RuntimeError("mkvpropedit not available")
        print(f"  Applying display dimensions {display_width}x{height} via mkvpropedit (in-place)...")
        cmd = [
            "mkvpropedit", input_file,
            "--edit", "track:v1",
            "--set", f"display-width={display_width}",
            "--set", f"display-height={height}"
        ]
        result = subprocess.run(cmd, capture_output=True, text=True)
        if result.returncode != 0:
            raise RuntimeError(f"mkvpropedit failed:\n{result.stderr}")

    elif ext == ".mp4":
        if not check_tool("MP4Box", "install_gpac.sh, at the top of this repository"):
            raise RuntimeError("MP4Box not available")
        # The w prefix makes MP4Box rewrite the H.264 header as well as the box.
        par = f"{'w' if aspect['h264'] else ''}{sar_num}:{sar_den}"
        where = "box and H.264 header" if aspect["h264"] else "box"
        print(f"  Applying PAR {sar_num}:{sar_den} to the MP4 {where} via MP4Box...")
        # MP4Box edits a copy beside the file. Only a copy that reads the
        # expected ratio everywhere replaces an ordinary original atomically.
        # Hard links require a non-atomic copy-back with a retained recovery
        # copy if it fails. MP4Box edits the copy in place rather than writing
        # with -out, which would re-interleave the packets.
        original = os.path.realpath(input_file)
        folder, name = os.path.split(original)
        fd, copy = tempfile.mkstemp(prefix=f".{name}.", suffix=".fix_sar.mp4", dir=folder)
        os.close(fd)
        keep_copy = False
        try:
            shutil.copyfile(original, copy)
            cmd = ["MP4Box", "-par", f"{aspect['track_id']}={par}", copy]
            result = subprocess.run(cmd, capture_output=True, text=True)
            if result.returncode != 0:
                raise RuntimeError(f"MP4Box failed; the original is unchanged:\n{result.stderr}")
            after = mp4_aspect(copy)
            if not mp4_aspect_matches(after, target):
                print_mp4_aspect(after)
                raise RuntimeError(f"MP4Box finished, but its copy does not read {expected_sar} "
                                   "everywhere; the original is unchanged")
            links = os.stat(original).st_nlink
            if links > 1:
                # The file has other names (hard links). Putting the copy in place
                # of this name would leave them on the old file, so the checked
                # copy is written into the file itself and every name gets it.
                # That write is not atomic: if it fails, the copy is kept.
                keep_copy = True
                # Announce the path before truncating the shared inode, so it
                # is available even if termination prevents exception handling.
                restore_command = shlex.join(["cp", "--", copy, original])
                print(f"[WARNING] Updating {links} hard-linked names non-atomically. "
                      f"Verified recovery copy: {copy}\n"
                      f"[WARNING] Recovery command if the write fails: {restore_command}\n"
                      "[WARNING] Use cp to copy the contents; mv would split the hard links.",
                      file=sys.stderr, flush=True)
                try:
                    shutil.copyfile(copy, original)
                    if not filecmp.cmp(copy, original, shallow=False):
                        raise RuntimeError("the written file differs from the verified copy")
                except BaseException as exc:
                    recovery = (f"{original} and its other hard-linked names may be incomplete; "
                                f"the verified corrected copy is kept as {copy}. "
                                "After resolving the write failure, copy its contents back with:\n"
                                f"  {restore_command}\n"
                                "Use cp to preserve every hard-linked name; mv would split the hard links.")
                    if isinstance(exc, Exception):
                        raise RuntimeError(f"Hard-link update failed: {exc}; {recovery}") from exc
                    # Preserve interruption semantics while still identifying
                    # the retained copy. A closed terminal must not mask it.
                    try:
                        print(f"[ERROR] Hard-link update interrupted: {recovery}",
                              file=sys.stderr, flush=True)
                    except OSError:
                        pass
                    raise
                keep_copy = False
                others = links - 1
                print(f"  {others} other {'name' if others == 1 else 'names'} for this file "
                      f"(hard {'link' if others == 1 else 'links'}) now read {expected_sar} too.")
            else:
                shutil.copymode(original, copy)
                os.replace(copy, original)
        finally:
            if not keep_copy and os.path.exists(copy):
                os.unlink(copy)

    else:
        raise RuntimeError(f"Unsupported container '{ext}'. Supported: .mkv, .mp4")

    # Verify
    _, _, new_sar, new_dar = get_stream_info(input_file)
    print(f"  ✅ Done. SAR now: {new_sar}  DAR now: {new_dar}")
    print("  Note: No backup created — the streams are not re-encoded, only their aspect metadata changes.")
    return True


def parse_arguments():
    parser = argparse.ArgumentParser(
        description="Check and fix SAR metadata in video files without re-encoding.",
        epilog="""
Examples:
  %(prog)s video.mkv                        # Check and fix using auto-detected SAR from source
  %(prog)s video.mkv --sar 8:9             # Fix to explicit SAR (NTSC 4:3 camcorder/VHS)
  %(prog)s video.mkv --sar 32:27           # Fix to explicit SAR (NTSC 16:9 widescreen)
  %(prog)s video.mkv --check               # Just show SAR/DAR metadata, no changes
  %(prog)s *.mkv --check                   # Check metadata on multiple files
  %(prog)s *.mkv --sar 8:9 --dry-run       # Preview which files would be fixed
  %(prog)s video.mkv --source original.mp4 # Auto-detect SAR from the original source file
""",
        formatter_class=argparse.RawDescriptionHelpFormatter
    )
    parser.add_argument(
        "input_files",
        nargs="+",
        help="Video file(s) to check and fix."
    )
    expected = parser.add_mutually_exclusive_group()
    expected.add_argument(
        "--sar",
        metavar="W:H",
        help="Expected SAR to enforce (e.g. 8:9 for NTSC 4:3). "
             "Required unless --source is provided."
    )
    expected.add_argument(
        "--source",
        metavar="FILE",
        help="Auto-detect expected SAR from this source video file. "
             "For MKV, mkvmerge's display dimensions take precedence over the stream header."
    )
    parser.add_argument(
        "--dry-run",
        action="store_true",
        help="Report which files need fixing without modifying anything."
    )
    parser.add_argument(
        "--check",
        action="store_true",
        help="Print SAR/DAR metadata for each file and exit. No expected SAR required."
    )
    parser.add_argument(
        "-V", "--version", action="version",
        version=f"{os.path.basename(__file__)} {__version__}")
    return parser.parse_args()


def main() -> int:
    args = parse_arguments()

    # --check mode: just report metadata, no SAR required
    if args.check:
        if args.sar or args.source or args.dry_run:
            print("ERROR: --check cannot be combined with --sar, --source, or --dry-run.",
                  file=sys.stderr)
            return 2
        errors = 0
        for input_file in args.input_files:
            if not os.path.exists(input_file):
                print(f"\nWARNING: File not found: {input_file}")
                errors += 1
                continue
            try:
                width, height, sar, dar = get_stream_info(input_file)
                print(f"\n{input_file}")
                print(f"  Resolution : {width}x{height}")
                print(f"  SAR        : {sar}")
                print(f"  DAR        : {dar}")
                if os.path.splitext(input_file)[1].lower() == ".mp4":
                    aspect = mp4_aspect(input_file)
                    print_mp4_aspect(aspect)
                    recorded = [aspect["pasp"]] + aspect["stored"] + aspect["in_stream"]
                    if len({v or Fraction(1) for v in recorded}) > 1:
                        print("  ⚠️  The MP4 tag and the H.264 header disagree, so Chrome and "
                              "Firefox show different shapes. Set both with --sar W:H.")
            except Exception as e:
                print(f"\nERROR reading {input_file}: {e}")
                errors += 1
        return 1 if errors else 0

    # Determine expected SAR
    if args.source:
        if not os.path.isfile(args.source):
            print(f"ERROR: Source file not found: {args.source}", file=sys.stderr)
            return 2
        try:
            _, _, expected_sar, _ = get_stream_info(args.source)
        except MkvAspectUnknown as exc:
            print(f"ERROR: The source's pixel aspect cannot be established: {exc}. Nothing "
                  "was changed. Install mkvtoolnix, or give the ratio with --sar W:H.",
                  file=sys.stderr)
            return 1
        except (OSError, RuntimeError, ValueError, json.JSONDecodeError) as exc:
            print(f"ERROR: Could not inspect source file: {exc}", file=sys.stderr)
            return 1
        if not expected_sar or expected_sar in ("N/A", "0:1", "1:1"):
            # Still checked: a copy can carry a ratio its source does not, such as
            # an H.264 header saying 8:9 under an MKV display size that is square.
            recorded = ("has square pixels (SAR 1:1)" if expected_sar == "1:1"
                        else "records no pixel aspect, which plays as square pixels")
            print(f"Source file {args.source} {recorded}; checking for square pixels.")
            expected_sar = "1:1"
        else:
            print(f"Auto-detected SAR from source: {expected_sar}")
        try:
            expected_sar = normalize_sar(expected_sar)
        except ValueError as exc:
            print(f"ERROR: The source's SAR cannot be written: {exc}", file=sys.stderr)
            return 1
    elif args.sar:
        try:
            expected_sar = normalize_sar(args.sar)
        except ValueError as exc:
            print(f"ERROR: --sar {exc}", file=sys.stderr)
            return 2
    else:
        print("ERROR: Provide either --sar W:H or --source FILE to determine expected SAR.")
        return 2

    fixed = 0
    skipped = 0
    errors = 0

    for input_file in args.input_files:
        if not os.path.exists(input_file):
            print(f"\nWARNING: File not found: {input_file}")
            errors += 1
            continue
        try:
            was_fixed = fix_sar(input_file, expected_sar, dry_run=args.dry_run)
            if was_fixed:
                fixed += 1
            else:
                skipped += 1
        except Exception as e:
            print(f"\nERROR processing {input_file}: {e}")
            errors += 1

    print("\n--- Summary ---")
    print(f"  Files checked : {len(args.input_files)}")
    if args.dry_run:
        print(f"  Would fix     : {fixed}")
    else:
        print(f"  Fixed         : {fixed}")
    print(f"  Already correct: {skipped}")
    if errors:
        print(f"  Errors        : {errors}")
    return 1 if errors else 0


if __name__ == "__main__":
    raise SystemExit(main())
