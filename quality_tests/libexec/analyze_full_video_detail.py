#!/usr/bin/env python3
"""Measure per-frame SI and mean luma on the processed Hi8 reference."""

import argparse
import os
import subprocess
import tempfile
from pathlib import Path

__version__ = "1.0.0"


def read_metric(path, key):
    values = {}
    current_frame = None
    prefix = f"{key}="
    with path.open(encoding="utf-8") as handle:
        for line in handle:
            line = line.strip()
            if line.startswith("frame:"):
                current_frame = int(line.split()[0].split(":", 1)[1])
            elif current_frame is not None and line.startswith(prefix):
                values[current_frame] = float(line.split("=", 1)[1])
    if not values or set(values) != set(range(len(values))):
        raise SystemExit(f"non-contiguous or empty metadata in {path}")
    return [values[frame] for frame in range(len(values))]


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("-V", "--version", action="version", version=f"{Path(__file__).name} {__version__}")
    parser.add_argument("source")
    parser.add_argument("--output", required=True)
    parser.add_argument("--ffmpeg", required=True)
    parser.add_argument("--mask", type=int, required=True)
    parser.add_argument("--parity", choices=("bff", "tff"), required=True)
    parser.add_argument("--sample-rate", type=float, default=2)
    parser.add_argument("--chain", required=True, help="profile filter chain applied after bwdif")
    args = parser.parse_args()

    with tempfile.TemporaryDirectory(prefix="full-video-detail.") as work_dir:
        work_path = Path(work_dir)
        si_metadata = work_path / "si.txt"
        luma_metadata = work_path / "luma.txt"
        filters = (
            f"bwdif=mode=1:parity={args.parity}:deint=0,format=yuv420p,{args.chain}"
        )
        if args.mask:
            filters += f",drawbox=y=ih-{args.mask}:h={args.mask}:color=black:t=fill"
        filters += (
            f",fps={args.sample_rate},signalstats,siti=print_summary=0,"
            f"metadata=print:key=lavfi.signalstats.YAVG:file='{luma_metadata}',"
            f"metadata=print:key=lavfi.siti.si:file='{si_metadata}'"
        )
        command = [
            args.ffmpeg, "-hide_banner", "-loglevel", "warning", "-stats", "-i", args.source,
            "-map", "0:v:0", "-an", "-vf", filters, "-f", "null", "-",
        ]
        result = subprocess.run(command, stdout=subprocess.DEVNULL, check=False)
        if result.returncode:
            raise SystemExit(f"FFmpeg detail analysis failed with status {result.returncode}")
        si_values = read_metric(si_metadata, "lavfi.siti.si")
        luma_values = read_metric(luma_metadata, "lavfi.signalstats.YAVG")
        if len(si_values) != len(luma_values):
            raise SystemExit(
                f"detail frame contract failed: SI has {len(si_values)} frames, "
                f"luma has {len(luma_values)}"
            )

    output = Path(args.output)
    output.parent.mkdir(parents=True, exist_ok=True)
    descriptor, temporary_name = tempfile.mkstemp(prefix=f".{output.name}.", dir=output.parent, text=True)
    try:
        with os.fdopen(descriptor, "w", encoding="utf-8", newline="") as handle:
            handle.write("frame\tspatial_information\tmean_luma\n")
            for frame, (si, luma) in enumerate(zip(si_values, luma_values)):
                handle.write(f"{frame}\t{si:.4f}\t{luma:.4f}\n")
        os.chmod(temporary_name, 0o644)
        os.replace(temporary_name, output)
    finally:
        if os.path.exists(temporary_name):
            os.unlink(temporary_name)


if __name__ == "__main__":
    main()
