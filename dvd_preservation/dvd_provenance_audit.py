#!/usr/bin/env python3
"""Reproducible, read-only structural provenance audit for DVD-Video ISOs.

Outputs:
  DVD_PROVENANCE.json  machine-readable observations
  DVD_PROVENANCE.md    human-readable factual inventory

The tool reports evidence present in the images. It does not infer ownership,
source media, recorder model, geographic location, or capture history.
"""

from __future__ import annotations

import argparse
import datetime as dt
import json
import re
import shutil
import subprocess
import sys
import tempfile
from collections import Counter
from pathlib import Path
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError
import os

__version__ = "1.0.0"

FPS = {1: 25.0, 3: 30000 / 1001}


def run(args: list[str], timeout: int = 300, binary: bool = False):
    result = subprocess.run(args, capture_output=True, timeout=timeout)
    if result.returncode != 0:
        raise RuntimeError(
            f"command failed ({result.returncode}): {args!r}\n"
            + result.stderr.decode("utf-8", "replace")[-1000:]
        )
    return result.stdout if binary else result.stdout.decode("utf-8", "replace")


def bcd(value: int) -> int:
    hi, lo = value >> 4, value & 15
    if hi > 9 or lo > 9:
        raise ValueError(f"invalid BCD byte 0x{value:02x}")
    return hi * 10 + lo


def dvd_time(raw: bytes) -> float:
    if len(raw) != 4:
        raise ValueError("DVD time must be four bytes")
    rate_code = raw[3] >> 6
    if rate_code not in FPS:
        raise ValueError(f"unsupported DVD frame-rate code {rate_code}")
    return (
        bcd(raw[0]) * 3600
        + bcd(raw[1]) * 60
        + bcd(raw[2])
        + bcd(raw[3] & 0x3F) / FPS[rate_code]
    )


def u16(data: bytes, offset: int) -> int:
    return int.from_bytes(data[offset : offset + 2], "big")


def u32(data: bytes, offset: int) -> int:
    return int.from_bytes(data[offset : offset + 4], "big")


def text_field(raw: bytes) -> str:
    return raw.decode("ascii", "replace").rstrip(" \0")


def parse_pvd(iso: Path, display_zone: ZoneInfo) -> dict:
    with iso.open("rb") as stream:
        stream.seek(16 * 2048)
        pvd = stream.read(2048)
    if len(pvd) != 2048 or pvd[0] != 1 or pvd[1:6] != b"CD001":
        raise ValueError("missing ISO 9660 primary volume descriptor at sector 16")

    def stamp(offset: int):
        raw = pvd[offset : offset + 17]
        digits = raw[:16].decode("ascii", "replace")
        if not digits.isdigit() or digits == "0" * 16:
            return None
        quarter_hours = int.from_bytes(raw[16:17], "big", signed=True)
        zone = dt.timezone(dt.timedelta(minutes=quarter_hours * 15))
        local = dt.datetime.strptime(digits[:14], "%Y%m%d%H%M%S").replace(
            microsecond=int(digits[14:16]) * 10000, tzinfo=zone
        )
        return {
            "raw": raw.hex(),
            "local": local.isoformat(),
            "offset_hours": quarter_hours / 4,
            "utc": local.astimezone(dt.timezone.utc).isoformat().replace("+00:00", "Z"),
            "display_time": local.astimezone(display_zone).isoformat(),
        }

    return {
        "system_id": text_field(pvd[8:40]),
        "volume_id": text_field(pvd[40:72]),
        "volume_set_id": text_field(pvd[190:318]),
        "publisher_id": text_field(pvd[318:446]),
        "data_preparer_id": text_field(pvd[446:574]),
        "application_id": text_field(pvd[574:702]),
        "creation_time": stamp(813),
        "modification_time": stamp(830),
    }


def parse_udfinfo(iso: Path) -> dict:
    values = {}
    for line in run(["udfinfo", str(iso)]).splitlines():
        if "=" in line:
            key, value = line.split("=", 1)
            if key in {
                "label", "uuid", "lvid", "vid", "fsid", "owner",
                "organization", "appid", "impid", "udfrev",
            }:
                values[key] = value.rstrip("\0")
    return values


def iso_listing(iso: Path) -> list[str]:
    return [line.strip() for line in run(["isoinfo", "-f", "-i", str(iso)]).splitlines()
            if line.strip().startswith("/")]


def extract_iso_file(iso: Path, member: str) -> bytes:
    return run(["isoinfo", "-i", str(iso), "-x", member], binary=True)


def ascii_strings(data: bytes, minimum: int = 4) -> list[str]:
    return [m.group().decode("ascii") for m in
            re.finditer(rb"[ -~]{" + str(minimum).encode() + rb",}", data)]


def merge_interval(intervals: list[tuple[int, int]], new: tuple[int, int]):
    start, end = new
    if end < start:
        return intervals
    result = []
    placed = False
    for old_start, old_end in intervals:
        if old_end + 1 < start:
            result.append((old_start, old_end))
        elif end + 1 < old_start:
            if not placed:
                result.append((start, end))
                placed = True
            result.append((old_start, old_end))
        else:
            start, end = min(start, old_start), max(end, old_end)
    if not placed:
        result.append((start, end))
    return result


def covered(intervals: list[tuple[int, int]], target: tuple[int, int]) -> bool:
    start, end = target
    return any(a <= start and end <= b for a, b in intervals)


def parse_pgcs(ifo: bytes, vts: str) -> list[dict]:
    """Parse VTS PGC programs and physical cell-sector references.

    These are PGCs, not necessarily user-visible DVD titles.  Sector references
    permit repeated/virtual PGCs to be distinguished from new recorded content.
    """
    if len(ifo) < 0xD0 or ifo[:12] != b"DVDVIDEO-VTS":
        return []
    sector = u32(ifo, 0xCC)
    base = sector * 2048
    if not sector or base + 8 > len(ifo):
        return []
    count = u16(ifo, base)
    pgcs = []
    for index in range(count):
        entry = base + 8 + index * 8
        if entry + 8 > len(ifo):
            break
        offset = base + u32(ifo, entry + 4)
        if offset + 0xEC > len(ifo):
            continue
        programs, cells_count = ifo[offset + 2], ifo[offset + 3]
        map_offset = offset + u16(ifo, offset + 0xE6)
        cell_offset = offset + u16(ifo, offset + 0xE8)
        if not programs or not cells_count:
            continue
        if map_offset + programs > len(ifo) or cell_offset + cells_count * 24 > len(ifo):
            continue
        cells = []
        valid = True
        for cell_index in range(cells_count):
            c = cell_offset + cell_index * 24
            try:
                duration = dvd_time(ifo[c + 4 : c + 8])
            except ValueError:
                valid = False
                break
            first_sector = u32(ifo, c + 8)
            last_sector = u32(ifo, c + 20)
            cells.append({
                "index": cell_index + 1,
                "duration": round(duration, 6),
                "first_sector": first_sector,
                "last_sector": last_sector,
                "sector_key": f"{vts}:{first_sector}-{last_sector}",
            })
        if not valid:
            continue
        starts = list(ifo[map_offset : map_offset + programs])
        durations = []
        for program_index, start_cell in enumerate(starts):
            end_cell = starts[program_index + 1] - 1 if program_index + 1 < programs else cells_count
            if not (1 <= start_cell <= end_cell <= cells_count):
                durations = []
                break
            durations.append(round(sum(c["duration"] for c in cells[start_cell - 1:end_cell]), 6))
        if durations:
            pgcs.append({
                "vts": vts,
                "pgc_index": index + 1,
                "program_durations": durations,
                "duration": round(sum(durations), 6),
                "cells": cells,
            })
    return pgcs


def account_content(pgcs: list[dict]) -> dict:
    """Mark PGCs as new, reused, partial reuse, or dummy by sector coverage."""
    coverage: dict[str, list[tuple[int, int]]] = {}
    content = []
    reused = []
    dummies = []
    for pgc in pgcs:
        if pgc["duration"] <= 2.0:
            pgc["content_role"] = "dummy"
            dummies.append(pgc)
            continue
        new_cells = 0
        for cell in pgc["cells"]:
            ranges = coverage.setdefault(pgc["vts"], [])
            interval = (cell["first_sector"], cell["last_sector"])
            if not covered(ranges, interval):
                new_cells += 1
        if new_cells == 0:
            pgc["content_role"] = "reused"
            reused.append(pgc)
            continue
        pgc["content_role"] = "new" if new_cells == len(pgc["cells"]) else "partial-reuse"
        content.append(pgc)
        for cell in pgc["cells"]:
            key = pgc["vts"]
            coverage[key] = merge_interval(
                coverage.setdefault(key, []),
                (cell["first_sector"], cell["last_sector"]),
            )
    return {
        "content_pgcs": content,
        "reused_pgcs": reused,
        "dummy_pgcs": dummies,
        "unique_runtime": round(sum(p["duration"] for p in content), 6),
    }


def chapter_class(content_pgcs: list[dict]) -> str:
    intervals = []
    for pgc in content_pgcs:
        values = pgc["program_durations"]
        if len(values) > 1:
            intervals.extend(values[:-1])  # final interval is normally a remainder
    if not intervals:
        return "none"
    # NTSC-authored boundaries can alternate by roughly half a second because
    # chapter points land on legal frame/GOP boundaries.
    tolerance = 0.75
    five = [abs(value - 300.0) <= tolerance for value in intervals]
    # A partial first interval can result when the recorder's global five-minute
    # counter continues across a title boundary.
    nonfirst = []
    for pgc in content_pgcs:
        values = pgc["program_durations"][:-1]
        nonfirst.extend(values[1:] if len(values) > 1 else [])
    if all(abs(value - 300.0) <= tolerance for value in nonfirst) and all(
        abs(p["program_durations"][0] - 300.0) <= tolerance
        or p["program_durations"][0] < 300.0
        for p in content_pgcs if len(p["program_durations"]) > 1
    ):
        return "auto-5min"
    fraction = sum(five) / len(five)
    return "mixed" if fraction >= 0.4 else "manual"


def ffprobe_duration(path: Path):
    if not path.exists():
        return None
    try:
        value = run([
            "ffprobe", "-v", "error", "-show_entries", "format=duration",
            "-of", "default=noprint_wrappers=1:nokey=1", str(path),
        ], timeout=60).strip()
        return round(float(value), 6)
    except (RuntimeError, ValueError):
        return None


def decoded_title_comparison(iso: Path, title: int, mpg: Path, seconds: float) -> dict:
    """Compare one DVD title with the beginning of an MPG using decoded samples.

    This catches repeated pictures stored in distinct VOB sectors, which sector
    coverage alone cannot detect.  One 32x24 grayscale frame per second is used;
    timestamps, navigation packets, and MPEG encoding differences are ignored.
    """
    width, height, fps = 32, 24, 1
    with tempfile.TemporaryDirectory(prefix="dvd-prov-") as tmp:
        tmpdir = Path(tmp)
        title_vob = tmpdir / "title.vob"
        main_raw = tmpdir / "main.gray"
        title_raw = tmpdir / "title.gray"
        dumped = subprocess.run(
            ["mplayer", f"dvd://{title}", "-dvd-device", str(iso), "-dumpstream",
             "-dumpfile", str(title_vob), "-really-quiet"],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=300,
        )
        if dumped.returncode != 0 or not title_vob.exists():
            return {"status": "failed", "reason": "mplayer title extraction failed"}
        filters = f"fps={fps},scale={width}:{height},format=gray"
        commands = [
            ["ffmpeg", "-nostdin", "-v", "error", "-y", "-i", str(mpg),
             "-t", str(seconds + 3), "-map", "0:v:0", "-vf", filters,
             "-f", "rawvideo", str(main_raw)],
            ["ffmpeg", "-nostdin", "-v", "error", "-y", "-i", str(title_vob),
             "-map", "0:v:0", "-vf", filters, "-f", "rawvideo", str(title_raw)],
        ]
        for command in commands:
            converted = subprocess.run(
                command, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, timeout=300
            )
            if converted.returncode != 0:
                return {"status": "failed", "reason": "ffmpeg sample decode failed"}
        frame_size = width * height
        main_data, title_data = main_raw.read_bytes(), title_raw.read_bytes()
        main_frames = len(main_data) // frame_size
        title_frames = len(title_data) // frame_size
        if not main_frames or not title_frames:
            return {"status": "failed", "reason": "no decoded samples"}
        best = None
        for offset in range(-3, 4):
            start_main, start_title = max(offset, 0), max(-offset, 0)
            count = min(main_frames - start_main, title_frames - start_title)
            if count <= 0:
                continue
            a0, b0 = start_main * frame_size, start_title * frame_size
            length = count * frame_size
            squared = sum(
                (a - b) ** 2
                for a, b in zip(main_data[a0:a0 + length], title_data[b0:b0 + length])
            )
            mse = squared / length
            candidate = (mse, offset, count)
            if best is None or candidate < best:
                best = candidate
        mse, offset, count = best
        nrmse = (mse ** 0.5) / 255
        return {
            "status": "ok",
            "dvd_title": title,
            "sample_fps": fps,
            "sample_dimensions": f"{width}x{height}",
            "frames_compared": count,
            "best_offset_seconds": offset,
            "mean_squared_error": round(mse, 6),
            "normalized_rmse": round(nrmse, 6),
            "conclusion": "same-pictures" if nrmse < 0.08 else "different-pictures",
        }
def authoring_name(udf: dict, pvd: dict, strings: list[str]) -> str:
    parts = []
    impid = udf.get("impid", "").lstrip("*")
    if impid:
        parts.append(impid)
    if pvd.get("application_id") and pvd["application_id"] not in parts:
        parts.append(pvd["application_id"])
    for candidate in ("ULEAD-DVD", "DVD-VR01", "SONIC SOLUTIONS IMAGESCRIPT", "NERO BURNING ROM"):
        if candidate in strings and candidate not in parts:
            parts.append(candidate)
    return ", ".join(parts) or "unidentified"


def mplayer_stream_probe(iso: Path, frames: int = 1) -> dict:
    """Read title 1 stream headers and libdvdread's stable disc identifier."""
    result = subprocess.run(
        ["mplayer", "dvd://1", "-dvd-device", str(iso), "-frames", str(frames),
         "-vo", "null", "-ao", "null", "-identify"],
        stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=120,
    )
    text = result.stdout.decode("utf-8", "replace")
    found = {}
    wanted = {
        "ID_DVD_DISC_ID": "dvd_disc_id",
        "ID_VIDEO_FORMAT": "video_format",
        "ID_VIDEO_BITRATE": "video_header_bitrate",
        "ID_VIDEO_WIDTH": "video_width",
        "ID_VIDEO_HEIGHT": "video_height",
        "ID_VIDEO_FPS": "video_fps",
        "ID_VIDEO_ASPECT": "video_aspect",
        "ID_AUDIO_FORMAT": "audio_format",
        "ID_AUDIO_BITRATE": "audio_bitrate",
        "ID_AUDIO_RATE": "audio_sample_rate",
        "ID_AUDIO_NCH": "audio_channels",
        "ID_AUDIO_CODEC": "audio_codec",
    }
    for line in text.splitlines():
        if "=" not in line:
            continue
        key, value = line.split("=", 1)
        if key in wanted:
            found[wanted[key]] = value.strip()
    for key in ("video_header_bitrate", "video_width", "video_height",
                "audio_bitrate", "audio_sample_rate", "audio_channels"):
        if key in found:
            try:
                found[key] = int(found[key])
            except ValueError:
                pass
    for key in ("video_fps", "video_aspect"):
        if key in found:
            try:
                found[key] = float(found[key])
            except ValueError:
                pass
    if "audio_codec" not in found and found.get("audio_format") == "8192":
        found["audio_codec"] = "AC-3"
    if "audio_codec" not in found and (
        found.get("audio_bitrate"), found.get("audio_sample_rate"), found.get("audio_channels")
    ) == (256000, 48000, 2):
        found["audio_codec"] = "AC-3 (inferred from matching Funai profile)"
    found["status"] = "ok" if "video_width" in found else "failed"
    return found


def audit_iso(
    iso: Path,
    companion_dir: Path,
    display_zone: ZoneInfo,
    picture_compare: bool,
) -> dict:
    listing = iso_listing(iso)
    pvd = parse_pvd(iso, display_zone)
    udf = parse_udfinfo(iso)
    ifo_members = sorted(
        member for member in listing
        if re.search(r"/VIDEO_TS/VTS_\d+_0\.IFO;1$", member, re.I)
    )
    pgcs = []
    ifo_strings = []
    for member in ifo_members:
        data = extract_iso_file(iso, member)
        ifo_strings.extend(ascii_strings(data, 5))
        pgcs.extend(parse_pgcs(data, member.rsplit("/", 1)[-1]))
    vmg_member = next((x for x in listing if x.upper() == "/VIDEO_TS/VIDEO_TS.IFO;1"), None)
    if vmg_member:
        ifo_strings.extend(ascii_strings(extract_iso_file(iso, vmg_member), 5))
    rm_member = next((x for x in listing if x.upper() == "/VIDEO_RM/VIDEO_RM.IFO;1"), None)
    rm_strings = ascii_strings(extract_iso_file(iso, rm_member), 4) if rm_member else []
    recorder_text = []
    for value in rm_strings:
        if value not in {"DVDVRMANAGER", "FUNAI"} and value not in recorder_text:
            recorder_text.append(value)
    accounting = account_content(pgcs)
    stat = iso.stat()
    basename = iso.stem
    mpg = companion_dir / f"{basename}.mpg"
    mpg_duration = ffprobe_duration(mpg)
    mpg_size = mpg.stat().st_size if mpg.exists() else None
    mpg_mbps = (
        round(mpg_size * 8 / mpg_duration / 1_000_000, 6)
        if mpg_size and mpg_duration else None
    )
    physical_runtime = accounting["unique_runtime"]
    semantic_runtime = physical_runtime
    picture_checks = []
    picture_duplicate_pgcs = []
    # If the DVD has one additional content PGC whose duration closely explains
    # why its physical PGC runtime exceeds a companion MPEG, compare that DVD
    # title against the start of the MPEG.  This detects separately stored repeats.
    content_pgcs = accounting["content_pgcs"]
    if (picture_compare and mpg_duration and len(content_pgcs) == 2
            and physical_runtime - mpg_duration > 15):
        candidate = content_pgcs[1]
        if abs((physical_runtime - mpg_duration) - candidate["duration"]) < 15:
            check = decoded_title_comparison(
                iso, 2, mpg, min(candidate["duration"], mpg_duration)
            )
            check["pgc_index"] = candidate["pgc_index"]
            picture_checks.append(check)
            if check.get("conclusion") == "same-pictures":
                picture_duplicate_pgcs.append(candidate["pgc_index"])
                semantic_runtime = round(physical_runtime - candidate["duration"], 6)
    recorder = bool(rm_member and "FUNAI" in rm_strings and udf.get("impid") == "*PLUS")
    result = {
        "file": iso.name,
        "extension": iso.suffix,
        "size": stat.st_size,
        "mtime_utc": dt.datetime.fromtimestamp(stat.st_mtime, dt.timezone.utc).isoformat().replace("+00:00", "Z"),
        "mtime_display_time": dt.datetime.fromtimestamp(
            stat.st_mtime, dt.timezone.utc
        ).astimezone(display_zone).isoformat(),
        "pvd": pvd,
        "udf": udf,
        "paths": listing,
        "has_video_rm": rm_member is not None,
        "has_audio_ts": any(x.upper() == "/AUDIO_TS" for x in listing),
        "funai_marker": "FUNAI" in rm_strings,
        "dvdvrmanager_marker": "DVDVRMANAGER" in rm_strings,
        "dvd_vr01_marker": "DVD-VR01" in ifo_strings,
        "authoring_signature": authoring_name(udf, pvd, ifo_strings),
        "stream_probe": mplayer_stream_probe(iso, frames=1),
        "embedded_recorder_text": recorder_text,
        "classification": "funai-dvd+vr" if recorder else "pc-authored-or-reauthored",
        "pgcs": pgcs,
        "content_pgc_count": len(accounting["content_pgcs"]),
        "reused_pgc_count": len(accounting["reused_pgcs"]),
        "dummy_pgc_count": len(accounting["dummy_pgcs"]),
        "content_pgcs": [
            {"vts": p["vts"], "pgc_index": p["pgc_index"], "duration": p["duration"],
             "program_durations": p["program_durations"], "content_role": p["content_role"]}
            for p in accounting["content_pgcs"]
        ],
        "reused_pgcs": [
            {"vts": p["vts"], "pgc_index": p["pgc_index"], "duration": p["duration"],
             "content_role": p["content_role"]}
            for p in accounting["reused_pgcs"]
        ],
        "physical_pgc_runtime": physical_runtime,
        "picture_duplicate_pgcs": picture_duplicate_pgcs,
        "decoded_picture_checks": picture_checks,
        "unique_runtime": semantic_runtime,
        "chapter_pattern": chapter_class(accounting["content_pgcs"]),
        "companion_mpg": mpg.name if mpg.exists() else None,
        "companion_mpg_size": mpg_size,
        "companion_mpg_duration": mpg_duration,
        "companion_mpg_mbps": mpg_mbps,
    }
    result["whole_image_mbps"] = (
        round(stat.st_size * 8 / physical_runtime / 1_000_000, 3)
        if physical_runtime else None
    )
    stamp = pvd.get("creation_time")
    if stamp:
        pvd_epoch = dt.datetime.fromisoformat(stamp["utc"].replace("Z", "+00:00")).timestamp()
        result["mtime_matches_pvd_seconds"] = abs(stat.st_mtime - pvd_epoch) < 1
    else:
        result["mtime_matches_pvd_seconds"] = False
    return result


def hms(seconds) -> str:
    if seconds is None:
        return "—"
    return str(dt.timedelta(seconds=round(seconds)))


def md_escape(value: str) -> str:
    return value.replace("|", "\\|").replace("\0", "")


def make_report(records: list[dict], generated: str, root: Path, timezone: str) -> str:
    patterns = Counter(r["chapter_pattern"] for r in records)
    classifications = Counter(r["classification"] for r in records)
    signatures = Counter(r["authoring_signature"] for r in records)
    total_size = sum(r["size"] for r in records)
    total_runtime = sum(r["unique_runtime"] for r in records)
    lines: list[str] = []
    w = lines.append
    w("# DVD structural provenance inventory")
    w("")
    w(f"Generated {generated} from ISO images in `{md_escape(str(root))}`.")
    w("")
    w("This report records structural evidence found in the images. Authoring identifiers "
      "describe the implementation that wrote the final filesystem; they do not establish "
      "the complete capture, editing, copying, ownership, or physical-media history.")
    w("")
    w("## Summary")
    w("")
    w(f"- Images: {len(records)}")
    w(f"- Total image size: {total_size / 1_000_000_000:.3f} GB")
    w(f"- Audited unique PGC runtime: {hms(total_runtime)}")
    w(f"- Display timezone for converted timestamps: `{timezone}`")
    w("")
    w("### Structural classifications")
    w("")
    w("| Classification | Images |")
    w("|---|---:|")
    for name, count in classifications.most_common():
        w(f"| {md_escape(name)} | {count} |")
    w("")
    w("### Chapter patterns")
    w("")
    w("| Pattern | Images |")
    w("|---|---:|")
    for name, count in patterns.most_common():
        w(f"| {md_escape(name)} | {count} |")
    w("")
    w("`auto-5min` means the non-final chapter intervals form an approximately "
      "five-minute grid. It describes chapter structure, not recorder identity.")
    w("")
    w("### Authoring signatures")
    w("")
    w("| Observed signature | Images |")
    w("|---|---:|")
    for name, count in signatures.most_common():
        w(f"| {md_escape(name)} | {count} |")
    w("")
    w("## Per-image inventory")
    w("")
    w("| File | Size (GB) | Volume | PVD time | Converted time | Signature | "
      "Content/reused/dummy PGCs | Unique runtime | Chapter pattern | Companion MPG |")
    w("|---|---:|---|---|---|---|---:|---:|---|---|")
    for r in records:
        stamp = r["pvd"].get("creation_time") or {}
        companion = r["companion_mpg"] or "—"
        w(f"| `{md_escape(r['file'])}` | {r['size']/1_000_000_000:.3f} | "
          f"`{md_escape(r['pvd']['volume_id'])}` | {stamp.get('local', '—')} | "
          f"{stamp.get('display_time', '—')} | {md_escape(r['authoring_signature'])} | "
          f"{r['content_pgc_count']}/{r['reused_pgc_count']}/{r['dummy_pgc_count']} | "
          f"{hms(r['unique_runtime'])} | {r['chapter_pattern']} | "
          f"{md_escape(companion)} |")
    w("")
    w("## Method")
    w("")
    w("The audit reads ISO-9660 and UDF identification fields, inventories paths, parses "
      "DVD-Video IFO program chains and cell-sector ranges, and probes the first navigable "
      "title's stream headers. PGCs of two seconds or less are classified as dummy navigation. "
      "A substantive PGC wholly covered by earlier cell sectors is classified as reused rather "
      "than additional physical footage.")
    w("")
    w("When a same-stem MPEG companion is present, its size and duration are recorded. In the "
      "narrow case of one plausible separately stored repeat, decoded low-resolution samples "
      "may be compared unless `--no-picture-compare` was used. The JSON records every such "
      "comparison and whether it changed the unique-runtime estimate.")
    w("")
    w("## Limitations")
    w("")
    w("- PGCs are navigation structures, not universally equivalent to player-visible titles.")
    w("- Sector coverage detects reuse of the same sectors, not every separately stored duplicate.")
    w("- Embedded timestamps and timezone offsets may reflect authoring-software conventions or defects.")
    w("- ISO images do not normally prove the physical disc type, recorder serial number, source "
      "medium, ownership, or whether intermediate transcoding occurred.")
    w("- Encrypted or structurally damaged images may require separate recovery tools.")
    w("")
    w("The JSON is the authoritative detailed result and retains the complete parsed evidence.")
    w("")
    return "\n".join(lines)


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Create a reproducible structural provenance inventory for DVD-Video ISOs."
    )
    parser.add_argument("root", nargs="?", type=Path, default=Path.cwd(),
                        help="directory containing ISO images (default: current directory)")
    parser.add_argument("--json", type=Path,
                        help="JSON output (default: ROOT/DVD_PROVENANCE.json)")
    parser.add_argument("--markdown", type=Path,
                        help="Markdown output (default: ROOT/DVD_PROVENANCE.md)")
    parser.add_argument("--companion-dir", type=Path,
                        help="directory searched for same-stem .mpg files (default: ROOT)")
    parser.add_argument("--timezone", default="UTC",
                        help="IANA timezone for converted timestamps (default: UTC)")
    parser.add_argument("--no-picture-compare", action="store_true",
                        help="do not decode samples to test a possible separately stored repeat")
    parser.add_argument(
        "-V", "--version", action="version",
        version=f"{os.path.basename(__file__)} {__version__}")
    args = parser.parse_args()
    args.root = args.root.resolve()
    if not args.root.is_dir():
        parser.error(f"root is not a directory: {args.root}")
    args.json = (args.json or args.root / "DVD_PROVENANCE.json").resolve()
    args.markdown = (args.markdown or args.root / "DVD_PROVENANCE.md").resolve()
    companion_dir = (args.companion_dir or args.root).resolve()
    if not companion_dir.is_dir():
        parser.error(f"companion directory is not a directory: {companion_dir}")
    try:
        display_zone = ZoneInfo(args.timezone)
    except ZoneInfoNotFoundError:
        parser.error(f"unknown IANA timezone: {args.timezone}")
    required = ("isoinfo", "udfinfo", "mplayer", "ffmpeg", "ffprobe")
    missing = [name for name in required if shutil.which(name) is None]
    if missing:
        parser.error("required command(s) not found: " + ", ".join(missing))
    isos = sorted(args.root.glob("*.ISO")) + sorted(args.root.glob("*.iso"))
    # Avoid duplicates on case-insensitive filesystems.
    isos = list(dict.fromkeys(path.resolve() for path in isos))
    if not isos:
        parser.error(f"no ISO images found in {args.root}")
    records = []
    for index, iso in enumerate(isos, 1):
        print(f"[{index:02d}/{len(isos):02d}] {iso.name}", file=sys.stderr, flush=True)
        records.append(audit_iso(
            iso, companion_dir, display_zone, not args.no_picture_compare
        ))
    records.sort(key=lambda r: r["file"].lower())
    generated = dt.datetime.now(dt.timezone.utc).isoformat().replace("+00:00", "Z")
    document = {
        "schema": 2,
        "generated_utc": generated,
        "generator": Path(__file__).name,
        "root": str(args.root.resolve()),
        "display_timezone": args.timezone,
        "companion_directory": str(companion_dir),
        "picture_comparison_enabled": not args.no_picture_compare,
        "records": records,
    }
    args.json.parent.mkdir(parents=True, exist_ok=True)
    args.markdown.parent.mkdir(parents=True, exist_ok=True)
    args.json.write_text(json.dumps(document, indent=2, ensure_ascii=False) + "\n")
    args.markdown.write_text(
        make_report(records, generated, args.root, args.timezone) + "\n"
    )
    print(f"wrote {args.json}", file=sys.stderr)
    print(f"wrote {args.markdown}", file=sys.stderr)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
