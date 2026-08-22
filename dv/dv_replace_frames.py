#!/usr/bin/env python3
"""Exact raw-DV frame replacement helper for dv_replace_frames.sh."""

import argparse
import hashlib
import json
import os
from datetime import datetime, timezone

__version__ = "1.0.0"

FRAME_BYTES = 120_000
BLOCK_BYTES = 80
BLOCKS_PER_FRAME = FRAME_BYTES // BLOCK_BYTES
VIDEO_SECTION_TYPE = 4


def sha256_region(path, start, length):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        f.seek(start)
        remaining = length
        while remaining:
            data = f.read(min(1024 * 1024, remaining))
            if not data:
                raise RuntimeError(f"unexpected EOF while hashing {path}")
            h.update(data)
            remaining -= len(data)
    return h.hexdigest()


def frame_count(path):
    size = os.path.getsize(path)
    if size == 0 or size % FRAME_BYTES:
        raise ValueError(
            f"{path}: size {size} is not a non-zero multiple of {FRAME_BYTES}; "
            "only raw NTSC DV is supported")
    return size // FRAME_BYTES


def section_counts(frame):
    counts = {}
    for pos in range(0, FRAME_BYTES, BLOCK_BYTES):
        section = (frame[pos] >> 5) & 0x07
        counts[section] = counts.get(section, 0) + 1
    return counts


def replace_video_blocks(original, donor):
    out = bytearray(original)
    copied = 0
    for pos in range(0, FRAME_BYTES, BLOCK_BYTES):
        orig_type = (original[pos] >> 5) & 0x07
        donor_type = (donor[pos] >> 5) & 0x07
        if orig_type != donor_type:
            raise ValueError(
                f"DIF layout mismatch at block {pos // BLOCK_BYTES}: "
                f"original section={orig_type}, donor section={donor_type}")
        if orig_type == VIDEO_SECTION_TYPE:
            out[pos:pos + BLOCK_BYTES] = donor[pos:pos + BLOCK_BYTES]
            copied += 1
    # NTSC DV contains 10 DIF sequences, each with 135 video DIF blocks.
    if copied != 1350:
        raise ValueError(f"unexpected video DIF block count {copied}; expected 1350")
    return out, copied


def copy_exact(src, dst, length):
    remaining = length
    while remaining:
        data = src.read(min(4 * 1024 * 1024, remaining))
        if not data:
            raise RuntimeError("unexpected EOF during copy")
        dst.write(data)
        remaining -= len(data)


def main() -> int:
    p = argparse.ArgumentParser(
        description="Replace an exact frame range in a raw NTSC DV file."
    )
    p.add_argument("--original", required=True, metavar="FILE",
                   help="raw DV file containing the frames to replace")
    p.add_argument("--donor", required=True, metavar="FILE",
                   help="raw DV file supplying the replacement frames")
    p.add_argument("--output", required=True, metavar="FILE",
                   help="new repaired DV file; must not already exist")
    p.add_argument("--original-start", required=True, type=int, metavar="FRAME",
                   help="first frame to replace in the original (zero-based)")
    p.add_argument("--original-end", required=True, type=int, metavar="FRAME",
                   help="last frame to replace in the original (inclusive)")
    p.add_argument("--donor-start", required=True, type=int, metavar="FRAME",
                   help="first donor frame to copy (zero-based)")
    p.add_argument("--mode", choices=("full-frame", "video-only"), required=True,
                   help="replace complete DV frames or video DIF blocks only")
    p.add_argument("--record", required=True, metavar="FILE",
                   help="new JSON provenance record; must not already exist")
    p.add_argument(
        "-V", "--version", action="version",
        version=f"{os.path.basename(__file__)} {__version__}")
    args = p.parse_args()

    original = os.path.abspath(args.original)
    donor = os.path.abspath(args.donor)
    output = os.path.abspath(args.output)
    record = os.path.abspath(args.record)
    if output in (original, donor):
        raise SystemExit("output must not overwrite either input")
    if os.path.exists(output):
        raise SystemExit(f"output already exists: {output}")
    if os.path.exists(record):
        raise SystemExit(f"record already exists: {record}")

    original_frames = frame_count(original)
    donor_frames = frame_count(donor)
    count = args.original_end - args.original_start + 1
    if count <= 0:
        raise SystemExit("original end frame must be >= start frame")
    if args.original_start < 0 or args.original_end >= original_frames:
        raise SystemExit("original replacement range is outside the file")
    if args.donor_start < 0 or args.donor_start + count > donor_frames:
        raise SystemExit("donor replacement range is outside the file")

    prefix_bytes = args.original_start * FRAME_BYTES
    replace_bytes = count * FRAME_BYTES
    suffix_start = prefix_bytes + replace_bytes
    original_size = os.path.getsize(original)
    temp = output + ".partial"
    copied_video_blocks = 0
    try:
        with open(original, "rb") as src, open(donor, "rb") as dn, open(temp, "xb") as dst:
            copy_exact(src, dst, prefix_bytes)
            dn.seek(args.donor_start * FRAME_BYTES)
            if args.mode == "full-frame":
                copy_exact(dn, dst, replace_bytes)
            else:
                src.seek(prefix_bytes)
                for _ in range(count):
                    original_frame = src.read(FRAME_BYTES)
                    donor_frame = dn.read(FRAME_BYTES)
                    if len(original_frame) != FRAME_BYTES or len(donor_frame) != FRAME_BYTES:
                        raise RuntimeError("unexpected EOF in replacement interval")
                    repaired, copied = replace_video_blocks(original_frame, donor_frame)
                    copied_video_blocks += copied
                    dst.write(repaired)
            src.seek(suffix_start)
            copy_exact(src, dst, original_size - suffix_start)
            dst.flush()
            os.fsync(dst.fileno())
        if os.path.getsize(temp) != original_size:
            raise RuntimeError("repaired file size differs from original")
        os.replace(temp, output)
    except Exception:
        try:
            os.remove(temp)
        except FileNotFoundError:
            pass
        raise

    prefix_hash_original = sha256_region(original, 0, prefix_bytes)
    prefix_hash_output = sha256_region(output, 0, prefix_bytes)
    suffix_len = original_size - suffix_start
    suffix_hash_original = sha256_region(original, suffix_start, suffix_len)
    suffix_hash_output = sha256_region(output, suffix_start, suffix_len)
    if prefix_hash_original != prefix_hash_output or suffix_hash_original != suffix_hash_output:
        os.remove(output)
        raise RuntimeError("verification failed: bytes outside replacement interval changed")

    data = {
        "version": 1,
        "repaired_at": datetime.now(timezone.utc).isoformat(),
        "mode": args.mode,
        "frame_bytes": FRAME_BYTES,
        "original": original,
        "donor": donor,
        "output": output,
        "original_total_frames": original_frames,
        "donor_total_frames": donor_frames,
        "original_start_frame": args.original_start,
        "original_end_frame": args.original_end,
        "donor_start_frame": args.donor_start,
        "donor_end_frame": args.donor_start + count - 1,
        "replacement_frame_count": count,
        "video_dif_blocks_copied": copied_video_blocks,
        "prefix_sha256": prefix_hash_output,
        "suffix_sha256": suffix_hash_output,
        "output_sha256": sha256_region(output, 0, original_size),
    }
    os.makedirs(os.path.dirname(record), exist_ok=True)
    record_created = False
    try:
        with open(record, "x", encoding="utf-8") as f:
            record_created = True
            json.dump(data, f, indent=2)
            f.write("\n")
            f.flush()
            os.fsync(f.fileno())
    except Exception:
        # A repaired file without its required provenance record is not a
        # complete result. Remove both partial products so the command can be
        # retried safely.
        if record_created:
            try:
                os.remove(record)
            except FileNotFoundError:
                pass
        os.remove(output)
        raise
    print(json.dumps(data, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
