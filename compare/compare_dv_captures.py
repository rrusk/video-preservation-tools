#!/usr/bin/env python3
"""Describe, frame by frame, how two captures of the same DV recording differ.

Two FireWire captures of one digital tape should hold the same DV data, frame
for frame. Where they do not, the difference is either outside the picture and
sound (block ID bits, the header block, subcode timecode and date packs, VAUX
and AAUX packs), which a playback can read differently from the tape and a
different machine or capture setup can write differently, or a place where one
playing deck could not read the tape. A deck marks what it could not read: a video block it replaced
carries a nonzero status (STA) nibble, and an audio sample it could not read is
coded 0x8000. Those marks say which copy is damaged.

Frames are taken from each input byte for byte (an AVI's DV packets through the
data muxer, never the DV muxer, which rewrites subcode and VAUX) and paired by
their picture data, so a frame dropped or repeated by one capture is named
rather than making every later frame differ. Each paired frame is sorted into
identical, metadata only, picture differs or sound differs. A picture
difference is decoded, one frame per FFmpeg run, to measure what a viewer sees.
"""
from __future__ import annotations

import argparse
import collections
import difflib
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import traceback
from fractions import Fraction

try:
    import numpy as np
except ImportError:                       # reported by main(), so --help still works
    np = None

__version__ = "1.0.0"

DIF = 80                                  # bytes per DIF block
BLOCKS = 150                              # DIF blocks per DIF sequence
AUDIO_BLOCKS = [6 + 16 * n for n in range(9)]
VIDEO_BLOCKS = [b for b in range(6, BLOCKS) if (b - 6) % 16]
REQUIRED_TOOLS = ("ffmpeg",)
CHUNK = 400                               # frames compared per numpy step
VISIBLE = 16                              # luma levels: a larger change is one a viewer can see

# 525/60 and 625/50 DV: DIF sequences per frame, bytes per frame, frame rate.
STANDARDS = {
    "525/60": (10, 120000, Fraction(30000, 1001)),
    "625/50": (12, 144000, Fraction(25)),
}

# Where each 16-bit sample of a 525/60 frame lands: DIF sequence i, audio
# block j holds samples SHUFFLE_525[i][j] + 90 * n for n = 0..35, counted in
# interleaved stereo order (even = channel 1, odd = channel 2). This is the
# table FFmpeg's DV demuxer uses; the tests check the two agree.
SHUFFLE_525 = (
    (0, 30, 60, 20, 50, 80, 10, 40, 70), (6, 36, 66, 26, 56, 86, 16, 46, 76),
    (12, 42, 72, 2, 32, 62, 22, 52, 82), (18, 48, 78, 8, 38, 68, 28, 58, 88),
    (24, 54, 84, 14, 44, 74, 4, 34, 64), (1, 31, 61, 21, 51, 81, 11, 41, 71),
    (7, 37, 67, 27, 57, 87, 17, 47, 77), (13, 43, 73, 3, 33, 63, 23, 53, 83),
    (19, 49, 79, 9, 39, 69, 29, 59, 89), (25, 55, 85, 15, 45, 75, 5, 35, 65),
)
MIN_SAMPLES_525 = {0: 1580, 1: 1452, 2: 1053}      # by the AAUX SMP code
MIN_SAMPLES_625 = {0: 1896, 1: 1742, 2: 1264}
MAX_SAMPLES_525 = 10 * 9 * 36 // 2                  # sample slots per channel in a 525/60 frame
SAMPLE_RATES = {0: 48000, 1: 44100, 2: 32000}
METADATA = ("ids", "header", "subcode", "vaux", "aaux", "padding")
METADATA_NAMES = {
    "ids": "block ID bits", "header": "header block", "subcode": "subcode (timecode/date)",
    "vaux": "VAUX", "aaux": "AAUX", "padding": "unused audio slots",
}
PACK_NAMES = {0x13: "timecode", 0x14: "binary group", 0x50: "AAUX source", 0x51: "AAUX source control",
              0x52: "AAUX recording date", 0x53: "AAUX recording time", 0x60: "VAUX source",
              0x61: "VAUX source control", 0x62: "recording date", 0x63: "recording time"}


class InputError(Exception):
    """An input that cannot be read as DV."""


def info(message):
    print(f"[INFO] {message}", file=sys.stderr, flush=True)


def warn(message):
    print(f"[WARNING] {message}", file=sys.stderr, flush=True)


def usage_error(message):
    print(f"[ERROR] {message}", file=sys.stderr)
    print("Try 'compare_dv_captures.py --help' for more information.", file=sys.stderr)
    raise SystemExit(2)


def timestamp(frame, rate):
    millis = round(Fraction(frame) / rate * 1000)
    whole, millis = divmod(millis, 1000)
    return f"{whole // 3600:02d}:{whole // 60 % 60:02d}:{whole % 60:02d}.{millis:03d}"


def frames_text(first, count):
    return f"{first}" if count == 1 else f"{first}-{first + count - 1}"


def parse_args(argv=None):
    p = argparse.ArgumentParser(
        prog="compare_dv_captures.py",
        usage="compare_dv_captures.py [OPTIONS] FIRST SECOND\n"
              "       compare_dv_captures.py [OPTIONS] --pairs FILE",
        description="Describe, frame by frame, how two captures of the same DV recording "
                    "differ, and which copy each difference damages.",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog="""\
Arguments
  FIRST, SECOND   Two captures of the same recording: AVI (Type 1 or 2) or raw
                  DV. Other containers holding a DV video stream also work.

What each frame is called
  identical       every byte the same
  metadata only   differs only in block ID bits, the header block, subcode
                  (timecode, recording date), VAUX, AAUX packs other than the
                  source pack, or audio slots past the frame's sample count:
                  data outside the picture and sound. The log says what
                  differs: header bytes and their values, packs one copy has
                  and the other lacks or holds differently, block ID bits
  picture         video block data differs; the blocks a deck flagged (nonzero
                  STA) say which copy it could not read, and a flagged block
                  equal to the previous frame's is that deck repeating it.
                  Decoded, the frame shows how many pixels change, by how much,
                  where, and in which field rows
  sound           the samples a frame plays differ, or its AAUX source pack
                  (sample count, rate, quantization, channel type) does;
                  samples coded 0x8000 are ones a deck could not read, played
                  as silence. A copy is blamed only for those where the
                  copies differ

Frames only one capture holds (a drop or a repeat) are named, and whether each
repeats its neighbour. Sample-level audio needs 16-bit 525/60 audio; anything
else is described by audio block and says so.

Pairs file
  One pair per line: FIRST<TAB>SECOND, optionally <TAB>LABEL. Blank lines and
  lines starting with # are ignored. A summary table follows the pairs.

Exit status
  0  every pair has the same picture and sound, frame for frame
  1  a picture or sound difference, or frames only one capture holds
  2  usage error, or a pair that could not be compared (an input that cannot
     be read as DV, or an internal error); the other pairs are still compared
     and --report still written

Examples
  compare_dv_captures.py new/dv_2004.05.29_09-42-06.avi old/dv.20040529-094206.avi
  compare_dv_captures.py --first-name 2026 --second-name 2005 \\
      --report diffs.json --stills stills --pairs pairs.tsv

Dependencies
  ffmpeg, Python 3 with numpy
""")
    p.add_argument("inputs", nargs="*", metavar="FIRST SECOND", help=argparse.SUPPRESS)
    p.add_argument("--pairs", metavar="FILE",
                   help="compare every pair listed in FILE instead of FIRST SECOND")
    p.add_argument("--first-name", default="first", metavar="NAME",
                   help="what to call the first capture in the summary (default: first)")
    p.add_argument("--second-name", default="second", metavar="NAME",
                   help="what to call the second capture (default: second)")
    p.add_argument("--report", metavar="FILE",
                   help="also write every frame's description to FILE as JSON")
    p.add_argument("--stills", metavar="DIR",
                   help="write a PNG of each listed picture difference into DIR, sized "
                        "for a 3840x2160 screen: both frames, a map of where they differ, "
                        "and the changed area of each enlarged")
    p.add_argument("--max-listed", type=int, default=40, metavar="N",
                   help="frames listed per pair and per kind; the rest are counted "
                        "and are in --report (default: 40)")
    p.add_argument("--max-decoded", type=int, default=400, metavar="N",
                   help="picture differences decoded per pair (default: 400)")
    p.add_argument("--work-dir", metavar="DIR",
                   help="where frames taken out of an AVI are held while compared "
                        "(default: the system temporary directory)")
    p.add_argument("--force", action="store_true",
                   help="replace an existing --report file or --stills images")
    p.add_argument("-V", "--version", action="version", version=f"%(prog)s {__version__}")
    args = p.parse_args(argv)
    if args.pairs and args.inputs:
        usage_error("Give either FIRST SECOND or --pairs FILE, not both.")
    if not args.pairs and len(args.inputs) != 2:
        usage_error("Exactly two inputs are required (or --pairs FILE).")
    for name in ("max_listed", "max_decoded"):
        if getattr(args, name) < 0:
            usage_error(f"--{name.replace('_', '-')} must be zero or greater.")
    if args.first_name == args.second_name:
        usage_error("--first-name and --second-name must differ.")
    return args


def read_pairs(path):
    pairs = []
    try:
        with open(path, encoding="utf-8") as handle:
            lines = handle.read().splitlines()
    except OSError as exc:
        usage_error(f"Cannot read --pairs file: {exc}")
    for number, line in enumerate(lines, 1):
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        fields = line.split("\t")
        if len(fields) < 2 or not fields[0] or not fields[1]:
            usage_error(f"{path}:{number}: expected FIRST<TAB>SECOND[<TAB>LABEL]")
        label = fields[2].strip() if len(fields) > 2 and fields[2].strip() else None
        pairs.append((fields[0], fields[1], label))
    if not pairs:
        usage_error(f"No pairs in {path}.")
    return pairs


# ---------------------------------------------------------------------------
# Reading DV frames
# ---------------------------------------------------------------------------

class Capture:
    """The DV frames of one input, as an array (frames, sequences, 150, 80)."""

    def __init__(self, path, raw_path):
        self.path = path
        size = os.path.getsize(raw_path)
        if size < DIF * BLOCKS:
            raise InputError(f"{path}: no DV frames")
        with open(raw_path, "rb") as handle:
            head = handle.read(4)
        if head[0] >> 5 != 0:
            raise InputError(f"{path}: does not start with a DV header block")
        self.standard = "625/50" if head[3] & 0x80 else "525/60"
        self.sequences, self.frame_bytes, self.rate = STANDARDS[self.standard]
        if size % self.frame_bytes:
            raise InputError(f"{path}: {size} bytes of DV is not a whole number of "
                             f"{self.frame_bytes}-byte {self.standard} frames")
        self.count = size // self.frame_bytes
        self.frames = np.memmap(raw_path, dtype=np.uint8, mode="r",
                                shape=(self.count, self.sequences, BLOCKS, DIF))
        for start in range(0, self.count, CHUNK):
            bad = np.nonzero((self.frames[start:start + CHUNK, :, 0, 0] >> 5).any(axis=1))[0]
            if bad.size:
                raise InputError(f"{path}: frame {start + int(bad[0])} does not start "
                                 f"with a header block")

    def frame_bytes_at(self, i):
        return self.frames[i].tobytes()


RAW_DV_SECTIONS = (0, 1, 1, 2, 2, 2, 3, 4)     # header, 2 subcode, 3 VAUX, audio, video


def is_raw_dv(path):
    """True when the file starts with a DIF sequence: its first eight blocks
    carry the section types a DV frame begins with."""
    with open(path, "rb") as handle:
        head = handle.read(DIF * len(RAW_DV_SECTIONS))
    return (len(head) == DIF * len(RAW_DV_SECTIONS)
            and tuple(head[n * DIF] >> 5 for n in range(len(RAW_DV_SECTIONS))) == RAW_DV_SECTIONS)


def open_capture(path, work_dir):
    if not os.path.isfile(path):
        raise InputError(f"File not found: {path}")
    if is_raw_dv(path):
        return Capture(path, path)
    raw = os.path.join(work_dir, f"{len(os.listdir(work_dir))}.dv")
    info(f"Taking DV frames out of {path}")
    # -f data writes each packet as stored. The DV muxer (-f dv) would
    # regenerate subcode and VAUX, the very bytes compared here.
    cmd = ["ffmpeg", "-v", "error", "-nostdin", "-i", path, "-map", "0:v:0",
           "-c", "copy", "-f", "data", raw]
    result = subprocess.run(cmd, capture_output=True, text=True)
    if result.returncode != 0 or not os.path.exists(raw):
        raise InputError(f"{path}: FFmpeg could not read a DV video stream: "
                         f"{result.stderr.strip()[-300:]}")
    return Capture(path, raw)


# ---------------------------------------------------------------------------
# Pairing frames
# ---------------------------------------------------------------------------

def picture_keys(capture):
    """A digest of each frame's video block data (status nibble included)."""
    keys = []
    video = np.array(VIDEO_BLOCKS)
    for start in range(0, capture.count, CHUNK):
        chunk = np.ascontiguousarray(capture.frames[start:start + CHUNK][:, :, video, 3:])
        rows = chunk.reshape(len(chunk), -1)
        keys.extend(hashlib.blake2b(row.tobytes(), digest_size=16).digest() for row in rows)
    return keys


def pair_frames(keys_a, keys_b):
    """Runs of the two frame sequences: paired, in one only, or unpairable.

    Frames are matched by picture data. A stretch where both differ by the same
    number of frames is paired in order (a damaged frame does not match its
    counterpart); a stretch of different lengths on each side cannot be paired
    frame for frame and is reported as such."""
    runs = []
    matcher = difflib.SequenceMatcher(None, keys_a, keys_b, autojunk=False)
    for tag, a0, a1, b0, b1 in matcher.get_opcodes():
        if tag == "equal" or (tag == "replace" and a1 - a0 == b1 - b0):
            if runs and runs[-1][0] == "pair" and runs[-1][1] + runs[-1][3] == a0:
                runs[-1] = ("pair", runs[-1][1], runs[-1][2], runs[-1][3] + a1 - a0)
            else:
                runs.append(("pair", a0, b0, a1 - a0))
        elif tag == "delete":
            runs.append(("first_only", a0, b0, a1 - a0))
        elif tag == "insert":
            runs.append(("second_only", a0, b0, b1 - b0))
        else:
            runs.append(("unpaired", a0, b0, (a1 - a0, b1 - b0)))
    return runs


# ---------------------------------------------------------------------------
# Sorting paired frames
# ---------------------------------------------------------------------------

def section_differences(a, b):
    """Per frame of two equal-length frame arrays: which sections differ."""
    d = a != b
    audio, video = np.array(AUDIO_BLOCKS), np.array(VIDEO_BLOCKS)
    return {
        "ids": d[..., :3].any(axis=(1, 2, 3)),
        "header": d[:, :, 0, 3:].any(axis=(1, 2)),
        "subcode": d[:, :, 1:3, 3:].any(axis=(1, 2, 3)),
        "vaux": d[:, :, 3:6, 3:].any(axis=(1, 2, 3)),
        "aaux": d[:, :, audio, 3:8].any(axis=(1, 2, 3)),
        "audio": d[:, :, audio, 8:].any(axis=(1, 2, 3)),
        "video": d[:, :, video, 3:].any(axis=(1, 2, 3)),
    }


class MetadataDetail:
    """What the differences outside the picture and sound are, over a pair's
    paired frames: which header bytes differ and their values, which packs one
    copy has and the other lacks (an empty pack is all 0xFF) or holds
    differently, and which block ID bits differ."""

    def __init__(self):
        self.header = collections.Counter()      # (byte, frame parity, first value, second value) -> blocks
        self.header_blocks = [0, 0]              # header blocks in even and in odd frames
        self.packs = {}                          # section -> Counter of (kind, pack type)
        self.sync_ids = 0                        # subcode sync blocks whose ID bytes differ
        self.id_blocks = collections.Counter()   # ID byte -> blocks where it differs
        self.id_bits = collections.Counter()     # ID byte -> every bit that differs there

    def add(self, a, b, first_frame):
        """Frames a and b, paired in order; first_frame is a's first index in its capture."""
        n, seqs = a.shape[:2]
        even = (n + 1 - first_frame % 2) // 2
        self.header_blocks[0] += even * seqs
        self.header_blocks[1] += (n - even) * seqs
        # Header bytes are counted by the parity of the frame too: a bit that
        # alternates frame by frame in both copies, one frame out of step,
        # differs in every frame but is one difference.
        ha, hb = a[:, :, 0, 3:], b[:, :, 0, 3:]
        where = np.nonzero(ha != hb)
        if where[0].size:
            parity = (where[0].astype(np.int64) + first_frame) % 2
            keys = ((where[2].astype(np.int64) + 3) << 17 | parity << 16
                    | ha[where].astype(np.int64) << 8 | hb[where].astype(np.int64))
            for key, count in zip(*np.unique(keys, return_counts=True)):
                key = int(key)
                self.header[(key >> 17, key >> 16 & 1, key >> 8 & 0xFF, key & 0xFF)] += int(count)
        # Subcode: six sync blocks in each of two DIF blocks, each two ID bytes,
        # a parity byte and a 5-byte pack; VAUX: fifteen packs in each of three.
        sa = a[:, :, 1:3, 3:51].reshape(n, seqs, 2, 6, 8)
        sb = b[:, :, 1:3, 3:51].reshape(n, seqs, 2, 6, 8)
        self.sync_ids += int((sa[..., :2] != sb[..., :2]).any(axis=-1).sum())
        self._packs("subcode", sa[..., 3:], sb[..., 3:])
        self._packs("VAUX", a[:, :, 3:6, 3:78].reshape(n, seqs, 3, 15, 5),
                    b[:, :, 3:6, 3:78].reshape(n, seqs, 3, 15, 5))
        audio = np.array(AUDIO_BLOCKS)
        # A source pack that differs changes the sound and is described there.
        self._packs("AAUX", a[:, :, audio, 3:8], b[:, :, audio, 3:8], skip=0x50)
        d = a[..., :3] ^ b[..., :3]
        for byte in range(3):
            bits = d[..., byte]
            changed = bits != 0
            if changed.any():
                self.id_blocks[byte] += int(changed.sum())
                self.id_bits[byte] |= int(np.bitwise_or.reduce(bits[changed]))

    def _packs(self, section, pa, pb, skip=None):
        differ = (pa != pb).any(axis=-1)
        if not differ.any():
            return
        ta, tb = pa[..., 0][differ], pb[..., 0][differ]
        if skip is not None:
            keep = (ta != skip) & (tb != skip)
            ta, tb = ta[keep], tb[keep]
        counter = self.packs.setdefault(section, collections.Counter())
        for kind, mask, types in (("second only", (ta == 0xFF) & (tb != 0xFF), tb),
                                  ("first only", (tb == 0xFF) & (ta != 0xFF), ta),
                                  ("both, different", (ta != 0xFF) & (tb != 0xFF), ta)):
            for t, count in zip(*np.unique(types[mask], return_counts=True)):
                counter[(kind, int(t))] += int(count)

    def as_dict(self):
        return {
            "header_blocks": {"even": self.header_blocks[0], "odd": self.header_blocks[1]},
            "header": [{"byte": k[0], "frames": ("even", "odd")[k[1]], "first": f"{k[2]:02x}",
                        "second": f"{k[3]:02x}", "blocks": v} for k, v in sorted(self.header.items())],
            "packs": {section: [{"in": kind, "pack": PACK_NAMES.get(t, f"type 0x{t:02X}"), "count": v}
                                for (kind, t), v in counter.most_common()]
                      for section, counter in self.packs.items() if counter},
            "subcode_sync_ids": self.sync_ids,
            "id_bits": [{"byte": k, "bits": f"0x{self.id_bits[k]:02X}", "blocks": v}
                        for k, v in sorted(self.id_blocks.items())],
        }


def flagged_frames(capture):
    """Frames carrying a deck mark anywhere: a video block with nonzero STA, or
    an audio sample coded 0x8000."""
    video_marks = audio_marks = 0
    video, audio = np.array(VIDEO_BLOCKS), np.array(AUDIO_BLOCKS)
    for start in range(0, capture.count, CHUNK):
        chunk = capture.frames[start:start + CHUNK]
        video_marks += int(((chunk[:, :, video, 3] >> 4) != 0).any(axis=(1, 2)).sum())
        words = chunk[:, :, audio, 8:].reshape(len(chunk), -1, 2)
        audio_marks += int(((words[..., 0] == 0x80) & (words[..., 1] == 0)).any(axis=1).sum())
    return video_marks, audio_marks


# ---------------------------------------------------------------------------
# Sound
# ---------------------------------------------------------------------------

def _slots_525():
    slots = np.zeros((10, 9, 36), dtype=np.int64)
    for i, row in enumerate(SHUFFLE_525):
        for j, base in enumerate(row):
            slots[i, j] = base + 90 * np.arange(36)
    return slots


SLOTS_525 = None


class Pack(tuple):
    """What the AAUX source pack tells a player about a frame's sound: samples
    per channel, sampling-rate code (SMP), quantization code (QU) and channel
    type (STYPE) -- the fields FFmpeg's DV demuxer reads to decode it."""
    __slots__ = ()
    samples = property(lambda self: self[0])
    smp = property(lambda self: self[1])
    qu = property(lambda self: self[2])
    stype = property(lambda self: self[3])

    def text(self):
        rate = SAMPLE_RATES.get(self.smp)
        bits = {0: "16-bit", 1: "12-bit"}.get(self.qu, f"QU {self.qu}")
        return (f"{self.samples} samples per channel, "
                f"{f'{rate / 1000:g} kHz' if rate else f'SMP {self.smp}'}, {bits}, STYPE {self.stype}")


def source_pack(frame):
    """The frame's AAUX source pack as the first audio block carrying one
    gives it (FFmpeg also takes the first), or None if none does."""
    minimums = MIN_SAMPLES_525 if frame.shape[0] == 10 else MIN_SAMPLES_625
    for s in range(frame.shape[0]):
        for blk in AUDIO_BLOCKS:
            if frame[s, blk, 3] == 0x50:
                pc1, pc3, pc4 = int(frame[s, blk, 4]), int(frame[s, blk, 6]), int(frame[s, blk, 7])
                smp = (pc4 >> 3) & 7
                minimum = minimums.get(smp, 0)
                return Pack((minimum + (pc1 & 0x3F), smp, pc4 & 7, pc3 & 0x1F))
    return None


def pack_text(pack):
    return pack.text() if pack else "no readable source pack"


def samples_525(frame):
    """Interleaved 16-bit samples of a 525/60 frame, slot by slot, with a mask
    of those coded 0x8000 (unreadable)."""
    global SLOTS_525
    if SLOTS_525 is None:
        SLOTS_525 = _slots_525()
    pairs = frame[:, AUDIO_BLOCKS, 8:].reshape(10, 9, 36, 2).astype(np.int32)
    words = (pairs[..., 0] << 8) | pairs[..., 1]
    values = np.zeros(10 * 9 * 36, dtype=np.int32)
    errors = np.zeros(10 * 9 * 36, dtype=bool)
    values[SLOTS_525.ravel()] = np.where(words >= 0x8000, words - 0x10000, words).ravel()
    errors[SLOTS_525.ravel()] = (words == 0x8000).ravel()
    return values, errors


def unusable_pack(pack):
    """Why a frame's samples cannot be read one by one, or None if they can."""
    if pack is None:
        return "no readable AAUX source pack"
    if pack.qu != 0:
        return f"{'12' if pack.qu == 1 else 'non-16'}-bit audio (QU {pack.qu})"
    if pack.smp not in SAMPLE_RATES:
        return f"an unknown sampling rate (SMP {pack.smp})"
    # The pack's 6-bit count can say more than the frame has room for; such a
    # pack is damaged, and its count says nothing about the samples.
    if pack.samples > MAX_SAMPLES_525:
        return (f"a source pack declaring {pack.samples} samples per channel, more than "
                f"the {MAX_SAMPLES_525} a 525/60 frame holds")
    return None


def channels(mask):
    """[channel 1, channel 2] counts of an interleaved slot mask."""
    return [int(mask[0::2].sum()), int(mask[1::2].sum())]


def describe_sound(cap_a, cap_b, i, j):
    """How the sound two frames play differs, or None if it does not.

    A frame plays the samples its source pack counts, at the rate and
    quantization the pack gives, so a pack that differs is a sound difference
    even where every sample byte is the same. Sample slots past a frame's count
    are not played; a difference confined to them is not one."""
    fa, fb = cap_a.frames[i], cap_b.frames[j]
    audio = np.array(AUDIO_BLOCKS)
    blocks = int((fa[:, audio, 8:] != fb[:, audio, 8:]).any(axis=2).sum())
    pack_a, pack_b = source_pack(fa), source_pack(fb)
    result = {"blocks": blocks}
    if pack_a != pack_b:
        result["packs"] = [pack_text(pack_a), pack_text(pack_b)]
    elif not blocks:
        return None                       # other AAUX packs only
    why = ("625/50 audio" if cap_a.standard != "525/60" else
           unusable_pack(pack_a) or unusable_pack(pack_b))
    if why:
        result.update(kind="blocks", note="compared by audio block only: sample analysis needs "
                                          f"16-bit 525/60 audio, not {why}")
        return result

    used_a, used_b = 2 * pack_a.samples, 2 * pack_b.samples
    common, span = min(used_a, used_b), max(used_a, used_b)
    va, ea = samples_525(fa)
    vb, eb = samples_525(fb)
    va, vb = va[:span], vb[:span]
    differ = np.zeros(span, dtype=bool)
    differ[:common] = va[:common] != vb[:common]
    differ[common:] = True                # played by one copy only
    err_a = np.zeros(span, dtype=bool)
    err_a[:used_a] = ea[:used_a]
    err_b = np.zeros(span, dtype=bool)
    err_b[:used_b] = eb[:used_b]
    if not differ.any() and "packs" not in result:
        return None                       # only unplayed slots differ
    both_valid = differ & ~err_a & ~err_b
    both_valid[common:] = False
    rate = SAMPLE_RATES[pack_a.smp]
    where = np.nonzero(differ)[0]
    result.update({
        "kind": "samples", "samples_per_channel": pack_a.samples, "rate": rate,
        "differ": channels(differ),
        "one_copy_only": span - common,
        # Which copy a difference damages: its unreadable marks where the
        # copies differ. Marks both copies share at a position are no
        # difference and blame neither.
        "unreadable_first": channels(err_a & differ),
        "unreadable_second": channels(err_b & differ),
        "unreadable_in_both": channels(err_a & err_b & ~differ),
        "unreadable_first_frame": channels(err_a),
        "unreadable_second_frame": channels(err_b),
        "both_valid_differ": int(both_valid.sum()),
        "max_difference": int(np.abs(va[both_valid] - vb[both_valid]).max()) if both_valid.any() else 0,
        "from_ms": round(int(where.min() // 2) * 1000 / rate, 1) if where.size else None,
        "to_ms": round(int(where.max() // 2) * 1000 / rate, 1) if where.size else None,
    })
    return result


def sound_side(result):
    """Whose deck marked the samples that differ: first, second, both or
    neither. A source pack that differs is marked by neither."""
    a = sum(result.get("unreadable_first", [0]))
    b = sum(result.get("unreadable_second", [0]))
    return "both" if a and b else "first" if a else "second" if b else "neither"


# ---------------------------------------------------------------------------
# Picture
# ---------------------------------------------------------------------------

def decode_picture(frame_bytes, standard):
    """(Y, U, V planes, FFmpeg's messages) of one DV frame, decoded alone."""
    height = 480 if standard == "525/60" else 576
    cmd = ["ffmpeg", "-v", "warning", "-f", "dv", "-i", "pipe:0", "-map", "0:v:0",
           "-frames:v", "1", "-f", "rawvideo", "-pix_fmt", "yuv411p", "pipe:1"]
    result = subprocess.run(cmd, input=frame_bytes, capture_output=True)
    want = 720 * height + 2 * 180 * height
    if result.returncode != 0 or len(result.stdout) != want:
        return None, result.stderr.decode(errors="replace").strip()
    data = np.frombuffer(result.stdout, dtype=np.uint8)
    y = data[:720 * height].reshape(height, 720)
    u = data[720 * height:720 * height + 180 * height].reshape(height, 180)
    v = data[720 * height + 180 * height:].reshape(height, 180)
    return (y, u, v), result.stderr.decode(errors="replace")


def decoder_messages(text):
    """FFmpeg's messages as {message: count}, its 'repeated' lines folded in.

    FFmpeg decodes the frame once while probing the input and once for output,
    in two decoder contexts; each says the same thing about the same frame, so
    a message counts as often as the context that said it most."""
    per_context, last = {}, None
    for line in text.splitlines():
        repeated = re.search(r"Last message repeated (\d+) times", line)
        if repeated and last:
            per_context[last] += int(repeated.group(1))
            continue
        match = re.match(r"\s*\[([^]]+)\]\s*(.*)", line)
        context, message = (match.group(1), match.group(2).strip()) if match else ("", line.strip())
        if message:
            last = (context, message)
            per_context[last] = per_context.get(last, 0) + 1
    counts = {}
    for (_, message), n in per_context.items():
        counts[message] = max(counts.get(message, 0), n)
    return counts


def block_repeats(capture, i, s, blk):
    """Which neighbouring frame's same block this block's data equals,
    ignoring the status nibble: 'previous', 'next', or None."""
    here = capture.frames[i, s, blk]
    for name, other in (("previous", i - 1), ("next", i + 1)):
        if 0 <= other < capture.count:
            there = capture.frames[other, s, blk]
            if (here[4:] == there[4:]).all() and (here[3] & 0x0F) == (there[3] & 0x0F):
                return name
    return None


def describe_picture(cap_a, cap_b, i, j, decode):
    fa, fb = cap_a.frames[i], cap_b.frames[j]
    video = np.array(VIDEO_BLOCKS)
    va, vb = fa[:, video], fb[:, video]
    differ = (va[:, :, 3:] != vb[:, :, 3:]).any(axis=2)
    seqs, cols = np.nonzero(differ)
    sta_a, sta_b = va[:, :, 3] >> 4, vb[:, :, 3] >> 4
    result = {
        "blocks": int(differ.sum()), "of_blocks": int(differ.size),
        "sequences": sorted({int(s) for s in seqs}),
        "status_only": int((differ & (va[:, :, 4:] == vb[:, :, 4:]).all(axis=2)
                            & ((va[:, :, 3] & 0x0F) == (vb[:, :, 3] & 0x0F))).sum()),
    }
    for side, cap, frame_index, sta in (("first", cap_a, i, sta_a), ("second", cap_b, j, sta_b)):
        flagged = [(int(s), int(c)) for s, c in zip(seqs, cols) if sta[s, c]]
        repeats = {"previous": 0, "next": 0}
        for s, c in flagged:
            hit = block_repeats(cap, frame_index, s, VIDEO_BLOCKS[c])
            if hit:
                repeats[hit] += 1
        result[side] = {
            "flagged": len(flagged),
            "codes": sorted({f"0x{int(sta[s, c]):X}" for s, c in flagged}),
            "repeats_previous": repeats["previous"], "repeats_next": repeats["next"],
        }
    a_flags, b_flags = result["first"]["flagged"], result["second"]["flagged"]
    result["side"] = ("both" if a_flags and b_flags else "first" if a_flags else
                      "second" if b_flags else "neither")
    if decode:
        pa, ma = decode_picture(cap_a.frame_bytes_at(i), cap_a.standard)
        pb, mb = decode_picture(cap_b.frame_bytes_at(j), cap_b.standard)
        result["first"]["decoder"] = decoder_messages(ma)
        result["second"]["decoder"] = decoder_messages(mb)
        if pa is None or pb is None:
            result["decoded"] = {"error": "FFmpeg could not decode "
                                 + ("both frames" if pa is None and pb is None else
                                    "the first frame" if pa is None else "the second frame")}
        else:
            dy = np.abs(pa[0].astype(np.int16) - pb[0].astype(np.int16))
            dc = (pa[1] != pb[1]) | (pa[2] != pb[2])
            rows, columns = np.nonzero(dy)
            decoded = {"pixels": int(rows.size), "max": int(dy.max()),
                       "chroma_samples": int(dc.sum())}
            if rows.size:
                decoded.update({
                    "mean": round(float(dy[rows, columns].mean()), 1),
                    "box": [int(columns.min()), int(rows.min()), int(columns.max()), int(rows.max())],
                    "even_rows": int((rows % 2 == 0).sum()), "odd_rows": int((rows % 2 == 1).sum()),
                })
                vrows, vcols = np.nonzero(dy > VISIBLE)
                decoded["visible"] = int(vrows.size)
                if vrows.size:
                    decoded["visible_box"] = [int(vcols.min()), int(vrows.min()),
                                              int(vcols.max()), int(vrows.max())]
                    decoded["visible_tiles"] = len({(int(r) // 8, int(c) // 8)
                                                    for r, c in zip(vrows, vcols)})
            result["decoded"] = decoded
    return result


# A still is laid out for a 3840x2160 screen at 100%: the full width, and short
# enough to leave room for an image viewer's own bars above and below.
STILL_WIDTH, STILL_HEIGHT = 3840, 2000
GAP = 12                                  # pixels between and around the panels
TITLE_SIZE, CAPTION_SIZE = 28, 26         # font sizes, in pixels
LINE = 36                                 # height of a line of text
OVERVIEW_ROWS = 720                       # the whole frames are shown at most this tall
MARGIN = 8                                # stored pixels kept around the enlarged area
TICK = 10                                 # width of the marks beside the enlarged pictures
BACKGROUND, RED, YELLOW, CYAN = (0x30,) * 3, (255, 40, 40), (235, 215, 0), (0, 200, 255)


def picture_rgb(planes):
    """An RGB picture of decoded 4:1:1 planes, each chroma sample spread over
    the four pixels it covers (BT.601, studio range)."""
    y, u, v = (plane.astype(np.float32) for plane in planes)
    u = np.repeat(u, 4, axis=1) - 128
    v = np.repeat(v, 4, axis=1) - 128
    y = (y - 16) * 1.164
    rgb = np.stack([y + 1.596 * v, y - 0.392 * u - 0.813 * v, y + 2.017 * u], axis=-1)
    return np.clip(rgb + 0.5, 0, 255).astype(np.uint8)


def difference_map(ya, d, area):
    """The first picture dimmed to grey, with each pixel whose luma differs (by
    d) painted: red where a viewer can see it, yellow where the change is
    slight. A cyan frame marks the area shown enlarged."""
    grey = (40 + ya.astype(np.float32) * 0.35).astype(np.uint8)
    out = np.repeat(grey[..., None], 3, axis=2)
    out[(d > 0) & (d <= VISIBLE)] = YELLOW
    out[d > VISIBLE] = RED
    if area:
        x0, y0, x1, y1 = area
        height, width = ya.shape
        for x in (x0 - 2, x0 - 1, x1 + 1, x1 + 2):
            if 0 <= x < width:
                out[max(0, y0 - 2):min(height, y1 + 3), x] = CYAN
        for y in (y0 - 2, y0 - 1, y1 + 1, y1 + 2):
            if 0 <= y < height:
                out[y, max(0, x0 - 2):min(width, x1 + 3)] = CYAN
    return out


def enlarged_area(box, height, room_w, room_h):
    """(x0, y0, x1, y1, scale) of the area to enlarge: the changed pixels and a
    margin, magnified by the largest whole number (2 to 8) that fits the room,
    and widened to fill it. A whole-number scale keeps every row one height, so
    the two fields stay apart; the first row is even, the first field's."""
    need_w = min(720, box[2] - box[0] + 1 + 2 * MARGIN)
    need_h = min(height, box[3] - box[1] + 1 + 2 * MARGIN)
    scale = max(2, min(8, room_w // need_w, room_h // need_h))
    width, rows = min(720, room_w // scale), min(height, room_h // scale) // 2 * 2
    x0 = min(max(0, (box[0] + box[2] + 1 - width) // 2), 720 - width)
    y0 = min(max(0, (box[1] + box[3] + 1 - rows) // 2 // 2 * 2), height - rows)
    return x0, y0, x0 + width - 1, y0 + rows - 1, scale


def write_still(directory, stem, label, cap_a, cap_b, p, names, force):
    """One PNG of a picture difference, sized for a 3840x2160 screen: a heading,
    both whole frames beside a map of where they differ, and below them the
    changed area of each enlarged. Text sits above the pictures, never on them."""
    i, j = p["frame"], p["second_frame"]
    path = os.path.join(directory, f"{stem}_{i:06d}.png")
    if not force and os.path.exists(path):
        warn(f"Not replacing existing still {path} (use --force)")
        return []
    planes_a, _ = decode_picture(cap_a.frame_bytes_at(i), cap_a.standard)
    planes_b, _ = decode_picture(cap_b.frame_bytes_at(j), cap_b.standard)
    if planes_a is None or planes_b is None:
        warn(f"No still for {label} frame {i}: FFmpeg could not decode it")
        return []
    height = planes_a[0].shape[0]
    decoded = p.get("decoded") or {}
    box = decoded.get("visible_box") or decoded.get("box")
    head, details = picture_line(p, names)
    frame_text = f"frame {i}" + (f" ({names[1]} frame {j})" if j != i else "")
    title = [f"{label}   {frame_text}   {p['time']}   {head}"]
    title += [line for line in details if not line.startswith("FFmpeg on ")]

    # Rows from the top: heading, captions, whole frames, captions, enlarged area.
    title_h = len(title) * LINE
    scale = min((STILL_WIDTH - 4 * GAP) / (3 * 720), OVERVIEW_ROWS / height)
    inner = round(GAP / scale)                    # the gap before the frames are scaled
    strip_w = 3 * 720 + 2 * inner
    over_w, over_h = round(strip_w * scale) // 2 * 2, round(height * scale) // 2 * 2
    over_x, over_y = (STILL_WIDTH - over_w) // 2, GAP + title_h + GAP + LINE
    # The enlarged pictures each have a strip of marks to the left and above.
    marked = TICK + 2
    area = None
    total_h = over_y + over_h + GAP
    if box:
        room_w = (STILL_WIDTH - 3 * GAP) // 2 - marked
        room_h = STILL_HEIGHT - total_h - LINE - marked - GAP
        area = enlarged_area(box, height, room_w, room_h)
        zoom_h = (area[3] - area[1] + 1) * area[4]
        zoom_y = total_h + LINE + marked
        total_h = zoom_y + zoom_h + GAP

    d = np.abs(planes_a[0].astype(np.int16) - planes_b[0].astype(np.int16))
    rgb_a, rgb_b = picture_rgb(planes_a), picture_rgb(planes_b)
    strip = np.empty((height, strip_w, 3), dtype=np.uint8)
    strip[:] = BACKGROUND
    for k, panel in enumerate((rgb_a, rgb_b, difference_map(planes_a[0], d, area and area[:4]))):
        strip[:, k * (720 + inner):k * (720 + inner) + 720] = panel
    canvas = np.empty((total_h, STILL_WIDTH, 3), dtype=np.uint8)
    canvas[:] = BACKGROUND
    texts = [(GAP, GAP + n * LINE, TITLE_SIZE, "white", line) for n, line in enumerate(title)]
    panel_x = [over_x + round(k * (720 + inner) * scale) for k in range(3)]
    texts += [(panel_x[0], over_y - LINE + 4, CAPTION_SIZE, "yellow", f"{names[0]}, frame {i}"),
              (panel_x[1], over_y - LINE + 4, CAPTION_SIZE, "yellow", f"{names[1]}, frame {j}"),
              (panel_x[2], over_y - LINE + 4, CAPTION_SIZE, "yellow",
               f"where they differ: red more than {VISIBLE} levels, yellow less"
               + ("; cyan, the area enlarged below" if area else ""))]
    if area:
        x0, y0, x1, y1, zoom = area
        zoom_w = (x1 - x0 + 1) * zoom
        left = (STILL_WIDTH - 2 * (marked + zoom_w) - GAP) // 2 + marked
        captions = (f"{names[0]}: x {x0}-{x1}, y {y0}-{y1}, enlarged {zoom}x; "
                    f"the marks at the edges show the rows and columns that differ",
                    f"{names[1]}: the same area")
        part = d[y0:y1 + 1, x0:x1 + 1]
        for k, (rgb, caption) in enumerate(zip((rgb_a, rgb_b), captions)):
            x = left + k * (marked + zoom_w + GAP)
            crop = rgb[y0:y1 + 1, x0:x1 + 1]
            canvas[zoom_y:zoom_y + zoom_h, x:x + zoom_w] = np.repeat(np.repeat(crop, zoom, axis=0), zoom, axis=1)
            # Slight changes first, so a visible one in the same row or column wins.
            for colour, changed in ((YELLOW, part > 0), (RED, part > VISIBLE)):
                for r in np.nonzero(changed.any(axis=1))[0]:
                    canvas[zoom_y + r * zoom:zoom_y + (r + 1) * zoom, x - marked:x - 2] = colour
                for c in np.nonzero(changed.any(axis=0))[0]:
                    canvas[zoom_y - marked:zoom_y - 2, x + c * zoom:x + (c + 1) * zoom] = colour
            texts.append((x, zoom_y - marked - LINE + 4, CAPTION_SIZE, "yellow", caption))

    with tempfile.TemporaryDirectory(prefix="compare_dv_captures.") as tmp:
        canvas.tofile(os.path.join(tmp, "canvas.rgb"))
        strip.tofile(os.path.join(tmp, "strip.rgb"))
        draw = []
        for n, (x, y, size, colour, text) in enumerate(texts):
            with open(os.path.join(tmp, f"t{n}.txt"), "w", encoding="utf-8") as handle:
                handle.write(text)
            draw.append(f"drawtext=textfile=t{n}.txt:expansion=none:x={x}:y={y}:"
                        f"fontsize={size}:fontcolor={colour}")
        graph = (f"[1:v]scale={over_w}:{over_h}:flags=lanczos[o];"
                 f"[0:v][o]overlay={over_x}:{over_y}:format=rgb," + ",".join(draw))
        out = os.path.join(tmp, "still.png")
        cmd = ["ffmpeg", "-v", "error", "-nostdin", "-y",
               "-f", "rawvideo", "-pix_fmt", "rgb24", "-s", f"{STILL_WIDTH}x{total_h}", "-i", "canvas.rgb",
               "-f", "rawvideo", "-pix_fmt", "rgb24", "-s", f"{strip_w}x{height}", "-i", "strip.rgb",
               "-filter_complex", graph, "-frames:v", "1", "-pix_fmt", "rgb24", "still.png"]
        result = subprocess.run(cmd, capture_output=True, text=True, cwd=tmp)
        if result.returncode != 0 or not os.path.exists(out):
            warn(f"Could not write {path}: {result.stderr.strip()[-200:]}")
            return []
        shutil.copyfile(out, path)
    return [path]


# ---------------------------------------------------------------------------
# One pair
# ---------------------------------------------------------------------------

def compare_pair(first, second, label, args, work_root):
    with tempfile.TemporaryDirectory(prefix="compare_dv_captures.", dir=work_root) as work:
        needed = sum(os.path.getsize(p) for p in (first, second)
                     if os.path.isfile(p) and not is_raw_dv(p))
        free = shutil.disk_usage(work).free
        if needed > free:
            raise InputError(f"{work} has {free // 2**20} MiB free; taking the frames out of "
                             f"these inputs needs about {needed // 2**20} MiB (see --work-dir)")
        cap_a = open_capture(first, work)
        cap_b = open_capture(second, work)
        if cap_a.standard != cap_b.standard:
            raise InputError(f"{first} is {cap_a.standard} DV but {second} is {cap_b.standard}")
        info(f"Pairing {cap_a.count} and {cap_b.count} frames by picture data")
        runs = pair_frames(picture_keys(cap_a), picture_keys(cap_b))
        result = examine(cap_a, cap_b, runs, label, args)
        if args.stills and result["pictures"]:
            stills_for(result, cap_a, cap_b, args)
        return result


def examine(cap_a, cap_b, runs, label, args):
    rate = cap_a.rate
    counts = {"identical": 0, "metadata": 0, "picture": 0, "sound": 0}
    metadata = dict.fromkeys(METADATA, 0)
    detail = MetadataDetail()
    pictures, sounds, unpaired = [], [], []
    decoded = 0
    for run in runs:
        kind, a0, b0, n = run
        if kind != "pair":
            unpaired.append(describe_unpaired(cap_a, cap_b, run))
            continue
        for start in range(0, n, CHUNK):
            size = min(CHUNK, n - start)
            chunk_a = cap_a.frames[a0 + start:a0 + start + size]
            chunk_b = cap_b.frames[b0 + start:b0 + start + size]
            diff = section_differences(chunk_a, chunk_b)
            detail.add(chunk_a, chunk_b, a0 + start)
            for k in range(size):
                i, j = a0 + start + k, b0 + start + k
                sound = (describe_sound(cap_a, cap_b, i, j)
                         if diff["audio"][k] or diff["aaux"][k] else None)
                picture = None
                if diff["video"][k]:
                    picture = describe_picture(cap_a, cap_b, i, j, decoded < args.max_decoded)
                    decoded += 1
                    picture.update(frame=i, second_frame=j, time=timestamp(i, rate))
                    pictures.append(picture)
                if sound:
                    sound.update(frame=i, second_frame=j, time=timestamp(i, rate))
                    sounds.append(sound)
                if picture:
                    counts["picture"] += 1
                if sound:
                    counts["sound"] += 1
                if picture or sound:
                    continue
                touched = [s for s in METADATA[:-1] if diff[s][k]]
                if diff["audio"][k]:
                    touched.append("padding")
                if touched:
                    counts["metadata"] += 1
                    for s in touched:
                        metadata[s] += 1
                else:
                    counts["identical"] += 1
    flags_a, flags_b = flagged_frames(cap_a), flagged_frames(cap_b)
    return {
        "label": label,
        "first": {"path": cap_a.path, "frames": cap_a.count,
                  "picture_flag_frames": flags_a[0], "unreadable_audio_frames": flags_a[1]},
        "second": {"path": cap_b.path, "frames": cap_b.count,
                   "picture_flag_frames": flags_b[0], "unreadable_audio_frames": flags_b[1]},
        "standard": cap_a.standard,
        "paired": sum(r[3] for r in runs if r[0] == "pair"),
        "counts": counts, "metadata": metadata, "metadata_detail": detail.as_dict(),
        "pictures": pictures, "sounds": sounds, "unpaired": unpaired,
        "decoded": min(decoded, args.max_decoded), "picture_frames": decoded,
    }


def describe_unpaired(cap_a, cap_b, run):
    kind, a0, b0, n = run
    if kind == "unpaired":
        return {"kind": kind, "first_frames": [a0, n[0]], "second_frames": [b0, n[1]],
                "time": timestamp(a0, cap_a.rate)}
    cap, start = (cap_a, a0) if kind == "first_only" else (cap_b, b0)
    # Of two identical neighbours, which one the pairing calls extra is
    # arbitrary, so a repeat is a frame equal to the one before or after it.
    repeats = 0
    video = np.array(VIDEO_BLOCKS)
    for f in range(start, start + n):
        if any(0 <= g < cap.count and (cap.frames[f][:, video, 4:] == cap.frames[g][:, video, 4:]).all()
               for g in (f - 1, f + 1)):
            repeats += 1
    return {"kind": kind, "frames": [start, n], "time": timestamp(start, cap.rate),
            "at_other": b0 if kind == "first_only" else a0, "repeats_neighbour": repeats}


# ---------------------------------------------------------------------------
# Writing it out
# ---------------------------------------------------------------------------

def plural(n, word):
    return f"{n:,} {word}{'' if n == 1 else 's'}"


def picture_line(p, names):
    text = [f"{p['blocks']} of {p['of_blocks']} video blocks differ "
            f"(DIF sequence{'s' if len(p['sequences']) > 1 else ''} "
            f"{', '.join(map(str, p['sequences']))})"]
    if p["status_only"]:
        text.append(f"{p['status_only']} differ only in their status flag")
    details = []
    for side, name in (("first", names[0]), ("second", names[1])):
        s = p[side]
        if not s["flagged"]:
            continue
        line = (f"{name}: {s['flagged']} flagged by the deck as errors "
                f"(status {', '.join(s['codes'])})")
        repeats = []
        if s["repeats_previous"]:
            repeats.append(f"{s['repeats_previous']} hold the previous frame's block")
        if s["repeats_next"]:
            repeats.append(f"{s['repeats_next']} hold the next frame's block")
        if repeats:
            line += ", " + " and ".join(repeats)
        details.append(line)
    if not details:
        details.append("neither copy flags them; compare by eye")
    decoded = p.get("decoded")
    if decoded is None:
        details.append("not decoded (--max-decoded reached)")
    elif "error" in decoded:
        details.append(decoded["error"])
    elif decoded["pixels"] == 0:
        details.append("decoded pictures identical"
                       + (f", chroma differs in {decoded['chroma_samples']} samples"
                          if decoded["chroma_samples"] else ""))
    else:
        x0, y0, x1, y1 = decoded["box"]
        fields = ("both fields" if decoded["even_rows"] and decoded["odd_rows"] else
                  "even rows only" if decoded["even_rows"] else "odd rows only")
        details.append(f"decoded: {decoded['pixels']:,} luma pixels differ, mean {decoded['mean']}, "
                       f"max {decoded['max']}, within x {x0}-{x1} y {y0}-{y1}, {fields}")
        if decoded["visible"]:
            vx0, vy0, vx1, vy1 = decoded["visible_box"]
            details.append(f"visible: {decoded['visible']:,} differ by more than {VISIBLE} levels, "
                           f"in {plural(decoded['visible_tiles'], '8x8 tile')} "
                           f"within x {vx0}-{vx1} y {vy0}-{vy1}")
        else:
            details.append(f"no pixel differs by more than {VISIBLE} levels")
    for side, name in (("first", names[0]), ("second", names[1])):
        for message, count in p[side].get("decoder", {}).items():
            details.append(f"FFmpeg on {name}: \"{message}\" x{count}")
    return "; ".join(text), details


def sound_line(s, names):
    details = []
    if s.get("packs"):
        details.append(f"AAUX source packs disagree, so the copies play different sound: "
                       f"{names[0]} {s['packs'][0]}; {names[1]} {s['packs'][1]}")
    if s["kind"] == "blocks":
        return f"{s['blocks']} audio blocks differ", details + [s["note"]]
    total = sum(s["differ"])
    head = (f"{total} samples differ (left {s['differ'][0]}, right {s['differ'][1]}) "
            f"from {s['from_ms']} to {s['to_ms']} ms into the frame" if total else
            "every sample both copies play is the same")
    if s["one_copy_only"]:
        details.append(f"{s['one_copy_only']} of them played by one copy only (its pack counts more)")
    for side, frame_side, name in (("unreadable_first", "unreadable_first_frame", names[0]),
                                   ("unreadable_second", "unreadable_second_frame", names[1])):
        left, right = s[side]
        if left or right:
            text = (f"{name}: {left + right} unreadable where the copies differ (coded 0x8000, "
                    f"played as silence): left {left}, right {right}")
            in_frame = sum(s[frame_side])
            if in_frame > left + right:
                text += f"; {in_frame} in the whole frame"
            details.append(text)
    shared = sum(s["unreadable_in_both"])
    if shared:
        details.append(f"{shared} samples unreadable in both copies alike (not a difference)")
    if s["both_valid_differ"]:
        details.append(f"{s['both_valid_differ']} samples readable in both differ, "
                       f"by up to {s['max_difference']}")
    if total and not any(sum(s[k]) for k in ("unreadable_first", "unreadable_second")):
        details.append("neither copy marks the samples that differ")
    return head, details


def runs_of(frames):
    out = []
    for f in frames:
        if out and out[-1][1] == f - 1:
            out[-1][1] = f
        else:
            out.append([f, f])
    return out


ID_FIELDS = {(0, 0x0F): "the Arb bits"}      # the arbitrary bits of each DIF block's ID


def header_lines(detail, names):
    """What differs in the header blocks, byte by byte."""
    totals = detail.get("header_blocks") or {"even": 0, "odd": 0}
    by_byte = {}
    for h in detail.get("header", []):
        by_byte.setdefault(h["byte"], []).append(h)
    lines = []
    for byte, entries in sorted(by_byte.items())[:4]:
        even = [h for h in entries if h["frames"] == "even"]
        odd = [h for h in entries if h["frames"] == "odd"]
        bits = 0
        for h in entries:
            bits |= int(h["first"], 16) ^ int(h["second"], 16)
        whole = (len(even) == 1 and len(odd) == 1 and even[0]["blocks"] == totals["even"]
                 and odd[0]["blocks"] == totals["odd"])
        if whole and (even[0]["first"], even[0]["second"]) == (odd[0]["second"], odd[0]["first"]):
            lines.append(f"header block byte {byte} alternates frame by frame in both copies, one frame "
                         f"out of step: {names[0]} has {even[0]['first']} on even frames and "
                         f"{odd[0]['first']} on odd, {names[1]} the reverse, so it differs in every "
                         f"frame (bit 0x{bits:02X})")
            continue
        values = collections.Counter()
        for h in entries:
            values[(h["first"], h["second"])] += h["blocks"]
        total = totals["even"] + totals["odd"]
        for (first, second), blocks in values.most_common(3):
            every = "every header block" if blocks == total else f"{blocks:,} of {total:,} header blocks"
            lines.append(f"header block byte {byte}: {first} in {names[0]}, {second} in {names[1]}, "
                         f"in {every} (bit{'s' if bin(bits).count('1') > 1 else ''} 0x{bits:02X})")
    if len(by_byte) > 4:
        lines.append(f"header block: {len(by_byte) - 4} more bytes differ (see --report)")
    return lines


def metadata_lines(detail, names):
    """Plain lines saying what differs outside the picture and sound."""
    lines = header_lines(detail, names)
    for section, packs in detail.get("packs", {}).items():
        def listed(kind):
            return ", ".join(f"{p['pack']} {p['count']:,}" for p in packs if p["in"] == kind)
        one = [f"{name} {listed(kind)}" for name, kind in ((names[0], "first only"), (names[1], "second only"))
               if listed(kind)]
        if one:
            lines.append(f"{section} packs one copy holds where the other's is empty (all FF): " + "; ".join(one))
        if listed("both, different"):
            lines.append(f"{section} packs both hold with different values: {listed('both, different')}")
    if detail.get("subcode_sync_ids"):
        lines.append(f"subcode sync block IDs differ in {detail['subcode_sync_ids']:,} sync blocks")
    for i in detail.get("id_bits", []):
        field = ID_FIELDS.get((i["byte"], int(i["bits"], 16)), f"bits {i['bits']}")
        lines.append(f"block IDs: {field} (byte {i['byte']}) differ in {i['blocks']:,} DIF blocks")
    return lines


def render_pair(result, names, max_listed, out):
    first, second = result["first"], result["second"]
    counts = result["counts"]
    title = result["label"] or os.path.basename(first["path"])
    out(f"=== {title}")
    out(f"{names[0]}: {first['path']} ({first['frames']:,} frames)")
    out(f"{names[1]}: {second['path']} ({second['frames']:,} frames)")
    if not result["unpaired"] and first["frames"] == second["frames"]:
        out(f"Pairing: all {result['paired']:,} frames paired one to one")
    else:
        out(f"Pairing: {result['paired']:,} frames paired; see 'Unpaired' below")
    out(f"  identical        {counts['identical']:>7,}")
    touched = ", ".join(f"{METADATA_NAMES[k]} {v:,}" for k, v in result["metadata"].items() if v)
    out(f"  metadata only    {counts['metadata']:>7,}" + (f"   {touched}" if touched else ""))
    sides = {}
    for p in result["pictures"]:
        sides[p["side"]] = sides.get(p["side"], 0) + 1
    out(f"  picture differs  {counts['picture']:>7,}" + side_text(sides, names))
    sides = {}
    for s in result["sounds"]:
        sides[sound_side(s)] = sides.get(sound_side(s), 0) + 1
    out(f"  sound differs    {counts['sound']:>7,}" + side_text(sides, names))
    out(f"Deck marks anywhere: {names[0]} {first['picture_flag_frames']} picture / "
        f"{first['unreadable_audio_frames']} sound frames; {names[1]} "
        f"{second['picture_flag_frames']} picture / {second['unreadable_audio_frames']} sound frames")
    lines = metadata_lines(result.get("metadata_detail") or {}, names)
    if lines:
        out("Outside the picture and sound, over all paired frames:")
        for line in lines:
            out(f"  {line}")
    for heading, items, liner in (("Picture", result["pictures"], picture_line),
                                  ("Sound", result["sounds"], sound_line)):
        if not items:
            continue
        spans = runs_of([x["frame"] for x in items])
        out(f"{heading} differences in {plural(len(spans), 'run')}: "
            + ", ".join(f"{a}" if a == b else f"{a}-{b}" for a, b in spans[:12])
            + (" ..." if len(spans) > 12 else ""))
        for x in items[:max_listed]:
            at = f"{x['frame']}" + (f" (={x['second_frame']})" if x["second_frame"] != x["frame"] else "")
            head, details = liner(x, names)
            out(f"  {at:>8}  {x['time']}  {head}")
            for d in details:
                out(f"{'':>24}{d}")
        if len(items) > max_listed:
            out(f"  ... {len(items) - max_listed:,} more (all in --report)")
    if result["picture_frames"] > result["decoded"]:
        out(f"Decoded {result['decoded']} of {result['picture_frames']} picture differences "
            f"(--max-decoded); the rest are described from the DV blocks only")
    if result["unpaired"]:
        out("Unpaired")
        for u in result["unpaired"]:
            if u["kind"] == "unpaired":
                (a0, na), (b0, nb) = u["first_frames"], u["second_frames"]
                out(f"  {names[0]} frames {frames_text(a0, na)} and {names[1]} frames "
                    f"{frames_text(b0, nb)} ({u['time']}) differ in number, so are not "
                    f"compared frame by frame")
            else:
                name = names[0] if u["kind"] == "first_only" else names[1]
                f0, n = u["frames"]
                rep = (f"; {u['repeats_neighbour']} the same picture as a neighbouring frame"
                       if u["repeats_neighbour"] else "")
                out(f"  only in {name}: {plural(n, 'frame')} {frames_text(f0, n)} "
                    f"({u['time']}){rep}")
    out(f"Result: {verdict(result, names)}")
    out("")


def side_text(sides, names):
    if not sides:
        return ""
    words = {"first": f"{names[0]} flagged", "second": f"{names[1]} flagged",
             "both": "both flagged", "neither": "neither flagged"}
    return "   " + ", ".join(f"{words[k]} {sides[k]}" for k in
                             ("first", "second", "both", "neither") if k in sides)


def verdict(result, names):
    parts = []
    for heading, items, side_of in (("picture", result["pictures"], lambda p: p["side"]),
                                    ("sound", result["sounds"], sound_side)):
        tally = {}
        for x in items:
            tally[side_of(x)] = tally.get(side_of(x), 0) + 1
        for key, text in (("first", f"{names[0]} damaged"), ("second", f"{names[1]} damaged"),
                          ("both", "both damaged"), ("neither", "unexplained")):
            if tally.get(key):
                parts.append(f"{text}: {plural(tally[key], heading + ' frame')}")
    missing = sum(u["frames"][1] for u in result["unpaired"] if u["kind"] != "unpaired")
    missing += sum(sum(n for _, n in (u["first_frames"], u["second_frames"]))
                   for u in result["unpaired"] if u["kind"] == "unpaired")
    if missing:
        parts.append(f"{plural(missing, 'frame')} not paired")
    return "; ".join(parts) if parts else "same picture and sound in every frame"


def render_table(results, names, out):
    out("=== Summary")
    header = ("pair", "frames", "meta", f"pic:{names[0]}", f"pic:{names[1]}", "pic:?",
              f"snd:{names[0]}", f"snd:{names[1]}", "snd:?", "unpaired")
    rows = []
    for r in results:
        if "error" in r:
            rows.append((r["label"], "error", "", "", "", "", "", "", "", ""))
            continue
        pic = {k: sum(1 for p in r["pictures"] if p["side"] == k) for k in ("first", "second", "both", "neither")}
        snd = {k: sum(1 for s in r["sounds"] if sound_side(s) == k) for k in ("first", "second", "both", "neither")}
        missing = sum(u["frames"][1] for u in r["unpaired"] if u["kind"] != "unpaired")
        missing += sum(a[1] + b[1] for a, b in ((u["first_frames"], u["second_frames"])
                                                for u in r["unpaired"] if u["kind"] == "unpaired"))
        rows.append((r["label"], str(r["first"]["frames"]), str(r["counts"]["metadata"]),
                     str(pic["first"] + pic["both"]), str(pic["second"] + pic["both"]), str(pic["neither"]),
                     str(snd["first"] + snd["both"]), str(snd["second"] + snd["both"]), str(snd["neither"]),
                     str(missing)))
    widths = [max(len(row[c]) for row in rows + [header]) for c in range(len(header))]
    for row in [header] + rows:
        out("  ".join(cell.ljust(widths[c]) if c == 0 else cell.rjust(widths[c])
                      for c, cell in enumerate(row)))
    out("pic/snd:NAME = frames where NAME's deck flagged the difference; ? = neither did; "
        "meta = metadata-only frames")
    bad = [r["label"] for r in results if "error" in r]
    if bad:
        out(f"Not compared: {', '.join(bad)}")


def main(argv=None):
    args = parse_args(argv)
    if np is None:
        print("[ERROR] numpy is required: sudo apt install python3-numpy", file=sys.stderr)
        return 2
    for tool in REQUIRED_TOOLS:
        if not shutil.which(tool):
            print(f"[ERROR] Required command not found: {tool}", file=sys.stderr)
            return 2
    if args.report and os.path.exists(args.report) and not args.force:
        print(f"[ERROR] Report already exists; refusing to replace it without --force: {args.report}",
              file=sys.stderr)
        return 2
    work_root = args.work_dir or tempfile.gettempdir()
    if not os.path.isdir(work_root):
        usage_error(f"--work-dir is not a directory: {work_root}")
    pairs = read_pairs(args.pairs) if args.pairs else [(args.inputs[0], args.inputs[1], None)]
    names = (args.first_name, args.second_name)
    if args.stills:
        os.makedirs(args.stills, exist_ok=True)

    results = []
    for first, second, label in pairs:
        label = label or os.path.basename(first)
        try:
            result = compare_pair(first, second, label, args, work_root)
        except Exception as exc:          # one pair's failure must not lose the others or the report
            if isinstance(exc, InputError):
                reason = str(exc)
                print(f"[ERROR] {label}: {reason}", file=sys.stderr)
            else:
                reason = f"internal error: {type(exc).__name__}: {exc}"
                print(f"[ERROR] {label}: {reason}", file=sys.stderr)
                traceback.print_exc()
            results.append({"label": label, "error": reason,
                            "first": {"path": first}, "second": {"path": second}})
            print(f"=== {label}\nNot compared: {reason}\n", flush=True)
            continue
        render_pair(result, names, args.max_listed, lambda line: print(line, flush=True))
        results.append(result)
    if len(pairs) > 1:
        render_table(results, names, print)
    if args.report:
        write_report(args.report, results, names)
        print(f"Report: {args.report}")
    if any("error" in r for r in results):
        return 2
    differs = any(r["pictures"] or r["sounds"] or r["unpaired"] for r in results)
    return 1 if differs else 0


def stills_for(result, cap_a, cap_b, args):
    """Stills of the listed picture differences, named for the pair's label."""
    stem = re.sub(r"[^A-Za-z0-9._-]+", "_", result["label"]).strip("_") or "pair"
    for p in result["pictures"][:args.max_listed]:
        p["stills"] = write_still(args.stills, stem, result["label"], cap_a, cap_b, p,
                                  (args.first_name, args.second_name), args.force)


def write_report(path, results, names):
    document = {"tool": "compare_dv_captures.py", "version": __version__,
                "names": list(names), "pairs": results}
    folder = os.path.dirname(os.path.abspath(path))
    fd, tmp = tempfile.mkstemp(prefix=".compare_dv_captures.", dir=folder)
    with os.fdopen(fd, "w", encoding="utf-8") as handle:
        json.dump(document, handle, indent=1)
        handle.write("\n")
    os.chmod(tmp, 0o644)
    os.replace(tmp, path)


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        print("\n[ERROR] Interrupted.", file=sys.stderr)
        sys.exit(130)
