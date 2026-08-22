#!/usr/bin/env python3
"""ocr_chapter_names.py -- OCR a DVD cover's chapter/figure list into a
names_file for edit_chapter_names.py.

Many DVD covers print a "CONTENT"
list of every figure/chapter on the back cover or insert. This script turns
a photo, scan, or PDF of that list into a plain-text names_file: one chapter
title per line, in the order OCR found them, ready to hand to
edit_chapter_names.py as its names_file argument (or to splice from with
[n]ew once you know where gaps are).

THIS IS A STARTING POINT, NOT A FINAL ANSWER. It cannot know:
  - The actual on-disc chapter order, which often does not match the
    cover's category groupings
  - Chapters present on the disc but omitted from the cover's summary
    list (the cover is marketing copy, not a complete chapter index).
  - Which printed line, if any, corresponds to the disc's actual
    "Intro" / "Welcome" / menu-only chapters before the figure content
    begins.
Always reconcile the OCR'd list against the disc by eye before treating it
as authoritative -- this script exists to save retyping, not rewatching.

------------------------------------------------------------------------
Usage
------------------------------------------------------------------------
    ./ocr_chapter_names.py <input> [options]

    <input>            A PDF, or an image (.png/.jpg/.tif/etc) of the
                        cover/insert page containing the chapter list.

Options:
    --page N           1-based PDF page number to use (default: 1).
                        Ignored for image inputs.
    --dpi N            Render DPI for PDF pages (default: 300 -- matches
                        typical cover-scan resolution; raise if OCR
                        accuracy is poor on a low-quality source PDF).
    --crop L,T,R,B     Pixel box (left,top,right,bottom) to crop to
                        before splitting into columns, in coordinates of
                        the rendered/loaded image at the given --dpi.
                        Default: the full image. Use --dump-preview
                        first to find these coordinates -- almost every
                        real cover needs a crop to exclude cover art,
                        logos, and disc-spec footers that would
                        otherwise OCR as line-noise.
    --columns N        Number of side-by-side text columns to split the
                        (cropped) region into before OCR (default: 1).
                        Required whenever the source uses a multi-column
                        layout -- OCR run across multiple columns at
                        once interleaves their lines unpredictably.
                        Columns are split into N equal-width vertical
                        strips; use --column-bounds for uneven columns.
    --column-bounds X1,X2,...  Explicit column boundary x-coordinates
                        (in the cropped image's coordinate space) if the
                        columns are not evenly sized. Overrides
                        --columns. Example: --column-bounds 0,650,1190
                        for a 3-column layout with specific widths.
    --dump-preview FILE  Save the cropped/column-divided region as an
                        image and exit without running OCR. Use this
                        first, every time, to dial in --crop and
                        --columns/--column-bounds before committing to
                        a full OCR pass -- getting the crop/columns
                        right matters far more than any OCR setting.
    --no-clean         Skip the built-in text cleanup pass (see CLEANUP
                        below). Use this to inspect raw OCR output when
                        diagnosing a poor source image.
    -o, --output FILE  Output names_file path.
                        Default: <input_stem>_names.txt
    -h, --help         Show this help and exit.

------------------------------------------------------------------------
Workflow
------------------------------------------------------------------------
1. Run once with --dump-preview to find your crop box and column
   layout, e.g.:
     ./ocr_chapter_names.py chapter_list.pdf --dump-preview preview.png
   View preview.png; it has no text yet, just confirms framing. Adjust
   --crop until the preview tightly bounds the chapter list (excluding
   cover art, headers like "Format/Sound/Region", barcodes, and
   disclaimer text -- all of these otherwise become OCR line-noise).

2. Once framing looks right, drop --dump-preview and run for real:
     ./ocr_chapter_names.py chapter_list.pdf --crop 90,540,1700,2000 \\
         --column-bounds 0,650,1190 -o chapter_names.txt

3. Open the output file and sanity-check it against the disc itself.
   Delete section headers, fix any OCR misreads, and reorder lines to
   match actual chapter order if needed -- the script preserves the
   cover's printed order, which is usually NOT disc order.

4. Feed the cleaned file to edit_chapter_names.py as names_file.

------------------------------------------------------------------------
CLEANUP (applied unless --no-clean)
------------------------------------------------------------------------
The default cleanup pass fixes issues empirically common to this kind of
source (clean printed sans-serif text on a scanned/photographed cover),
without attempting anything content-aware:
  - Leading "$" immediately before digits is corrected to "S" (e.g.
    "$1. TOPIC" -> "S1. TOPIC"). This is a near-universal tesseract
    misread of a stylised "S" prefix glyph against certain backgrounds;
    it has not been observed to occur anywhere else in this kind of
    source, so the substitution is applied only in that position.
  - Lines that are empty, pure punctuation, or under 2 characters are
    dropped (column-boundary noise, stray icon glyphs).
  - Repeated blank lines are collapsed.
  - Leading/trailing whitespace is trimmed.
This pass does NOT attempt to detect or remove section headers (e.g.
"SECTION ONE") or non-chapter boilerplate (e.g. "Format", "Sound",
"NTSC") that happens to fall inside your --crop box -- those are easiest
to remove by eye in the output file, since recognising them reliably
would require knowing the source's specific layout conventions.

------------------------------------------------------------------------
Dependencies (all available via apt)
------------------------------------------------------------------------
    Required: tesseract-ocr   (tesseract -- OCR engine)
               poppler-utils  (pdftoppm -- PDF page rendering)
               python3-pil    (Pillow -- image cropping/splitting)
"""
import argparse
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

from PIL import Image
import os

__version__ = "1.0.0"

PDF_SUFFIXES = {".pdf"}


def check_dependencies(*, pdf_input: bool, ocr_required: bool) -> None:
    """Exit with a clear message if a required external tool is missing,
    rather than letting subprocess raise a confusing FileNotFoundError
    partway through a run."""
    required = []
    if ocr_required:
        required.append("tesseract")
    if pdf_input:
        required.append("pdftoppm")
    missing = [tool for tool in required if shutil.which(tool) is None]
    if missing:
        sys.exit(
            "[ERROR] Required tool(s) not found on PATH: "
            + ", ".join(missing)
            + "\n        Install with: sudo apt install tesseract-ocr poppler-utils"
        )


def load_page_image(input_path: Path, page: int, dpi: int, tmp_dir: Path) -> Image.Image:
    """Return a PIL Image for the requested input, rendering PDF pages
    with pdftoppm (which correctly honours the PDF's /Rotate flag, unlike
    naively re-encoding the embedded raster -- a rotated cover scan is
    common and silently feeding OCR a sideways image is a frequent cause
    of poor results, including some of the trouble with plain ocrmypdf
    runs on rotated source PDFs)."""
    if input_path.suffix.lower() in PDF_SUFFIXES:
        out_prefix = tmp_dir / "page"
        subprocess.run(
            [
                "pdftoppm",
                "-png",
                "-r", str(dpi),
                "-f", str(page),
                "-l", str(page),
                str(input_path),
                str(out_prefix),
            ],
            check=True,
            capture_output=True,
        )
        rendered = sorted(tmp_dir.glob("page-*.png"))
        if not rendered:
            sys.exit(f"[ERROR] pdftoppm produced no output for page {page} of {input_path}")
        return Image.open(rendered[0])
    return Image.open(input_path)


def parse_crop(crop_arg: str, image: Image.Image) -> tuple:
    """Parse 'L,T,R,B' into a 4-tuple, validated against the image
    bounds. Returns the full image box if crop_arg is None."""
    if crop_arg is None:
        return (0, 0, image.width, image.height)
    parts = crop_arg.split(",")
    if len(parts) != 4:
        sys.exit(f"[ERROR] --crop must be 'L,T,R,B' (4 comma-separated integers), got: {crop_arg}")
    try:
        left, top, right, bottom = (int(p.strip()) for p in parts)
    except ValueError:
        sys.exit(f"[ERROR] --crop values must be integers, got: {crop_arg}")
    if not (0 <= left < right <= image.width and 0 <= top < bottom <= image.height):
        sys.exit(
            f"[ERROR] --crop {crop_arg} is out of bounds for a "
            f"{image.width}x{image.height} image."
        )
    return (left, top, right, bottom)


def parse_column_bounds(bounds_arg: str, columns_arg: int, region_width: int) -> list:
    """Return a list of (start, end) x-ranges, relative to the cropped
    region, for splitting into columns. --column-bounds takes priority
    over --columns when both somehow end up set."""
    if bounds_arg is not None:
        try:
            xs = [int(p.strip()) for p in bounds_arg.split(",")]
        except ValueError:
            sys.exit(f"[ERROR] --column-bounds values must be integers, got: {bounds_arg}")
        if xs != sorted(xs):
            sys.exit("[ERROR] --column-bounds values must be in increasing order.")
        edges = [0] + [x for x in xs if 0 < x < region_width] + [region_width]
        edges = sorted(set(edges))
        return list(zip(edges[:-1], edges[1:]))

    n = max(1, columns_arg)
    step = region_width / n
    return [(round(i * step), round((i + 1) * step)) for i in range(n)]


def ocr_column(image: Image.Image) -> str:
    """Run tesseract on a single column image with PSM 6 (uniform block
    of text) -- the right mode for a clean, single-column vertical list,
    which is what each split column is by construction. Multi-column
    PSM modes are deliberately not used here; column splitting upstream
    is what keeps OCR from interleaving unrelated columns' lines, which
    is the single biggest accuracy win for this kind of source."""
    with tempfile.NamedTemporaryFile(suffix=".png") as tmp:
        image.save(tmp.name)
        result = subprocess.run(
            ["tesseract", tmp.name, "stdout", "--psm", "6"],
            check=True,
            capture_output=True,
            text=True,
        )
    return result.stdout


def clean_lines(raw_text: str) -> list:
    """Apply the documented cleanup pass to raw per-column OCR text and
    return a list of surviving, trimmed lines in original order."""
    lines = []
    for line in raw_text.splitlines():
        line = line.strip()
        if not line:
            continue
        # Tesseract reliably misreads this cover's stylised "S" prefix
        # glyph as "$" immediately before a digit (e.g. "$1." -> "S1.").
        # Anchored to that exact position so it can't corrupt a
        # genuine dollar figure elsewhere in unrelated source material.
        line = re.sub(r"^\$(\d)", r"S\1", line)
        # Drop pure-punctuation or single-character noise lines --
        # typically stray icon glyphs or column-boundary artifacts that
        # survived cropping.
        alnum_count = sum(ch.isalnum() for ch in line)
        if alnum_count < 2:
            continue
        lines.append(line)
    return lines


def main() -> None:
    parser = argparse.ArgumentParser(
        description="OCR a DVD cover's chapter/figure list into a names_file "
        "for edit_chapter_names.py.",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog=__doc__,
    )
    parser.add_argument("input", help="PDF or image file containing the chapter list.")
    parser.add_argument("--page", type=int, default=1, help="1-based PDF page number (default: 1).")
    parser.add_argument("--dpi", type=int, default=300, help="PDF render DPI (default: 300).")
    parser.add_argument("--crop", metavar="L,T,R,B", help="Pixel crop box before column splitting.")
    parser.add_argument("--columns", type=int, default=1, help="Number of equal-width columns (default: 1).")
    parser.add_argument("--column-bounds", metavar="X1,X2,...", help="Explicit column boundary x-coordinates.")
    parser.add_argument("--dump-preview", metavar="FILE", help="Save the crop/column framing and exit (no OCR).")
    parser.add_argument("--no-clean", action="store_true", help="Skip the built-in text cleanup pass.")
    parser.add_argument("-o", "--output", help="Output names_file path.")
    parser.add_argument("-f", "--force", action="store_true",
                        help="replace an existing output or preview file")
    parser.add_argument(
        "-V", "--version", action="version",
        version=f"{os.path.basename(__file__)} {__version__}")
    args = parser.parse_args()

    input_path = Path(args.input)
    if not input_path.is_file():
        sys.exit(f"[ERROR] Input file not found: {input_path}")

    if args.page < 1:
        parser.error("--page must be at least 1")
    if args.dpi <= 0:
        parser.error("--dpi must be greater than zero")
    if args.columns < 1:
        parser.error("--columns must be at least 1")

    check_dependencies(
        pdf_input=input_path.suffix.lower() in PDF_SUFFIXES,
        ocr_required=not bool(args.dump_preview),
    )

    output_path = Path(args.output) if args.output else input_path.with_name(
        f"{input_path.stem}_names.txt"
    )
    selected_output = Path(args.dump_preview) if args.dump_preview else output_path
    if selected_output.resolve() == input_path.resolve():
        parser.error("output must not replace the source PDF or image")
    if selected_output.exists() and not args.force:
        sys.exit(f"[ERROR] Output already exists: {selected_output} (use --force to replace it)")

    with tempfile.TemporaryDirectory() as tmp_dir_str:
        tmp_dir = Path(tmp_dir_str)
        page_image = load_page_image(input_path, args.page, args.dpi, tmp_dir)

        crop_box = parse_crop(args.crop, page_image)
        region = page_image.crop(crop_box)

        col_ranges = parse_column_bounds(args.column_bounds, args.columns, region.width)
        columns = [region.crop((x0, 0, x1, region.height)) for x0, x1 in col_ranges]

        if args.dump_preview:
            # Draw column boundaries onto the cropped region so framing
            # and column splits can both be checked in one image,
            # before spending time on a real OCR pass.
            from PIL import ImageDraw

            preview = region.convert("RGB").copy()
            draw = ImageDraw.Draw(preview)
            for x0, _ in col_ranges[1:]:
                draw.line([(x0, 0), (x0, preview.height)], fill=(255, 0, 0), width=3)
            preview.save(args.dump_preview)
            print(f"Preview saved: {args.dump_preview}")
            print(f"  Cropped region: {region.width}x{region.height} px")
            print(f"  Column ranges (x0,x1): {col_ranges}")
            print("  Red lines mark column boundaries. Adjust --crop / "
                  "--columns / --column-bounds and re-run until this "
                  "tightly frames just the chapter list.")
            return

        print(f"Cropped region: {region.width}x{region.height} px, "
              f"{len(columns)} column(s)")

        all_lines = []
        for i, col_image in enumerate(columns, start=1):
            raw = ocr_column(col_image)
            lines = raw.splitlines() if args.no_clean else clean_lines(raw)
            print(f"  Column {i}: {len(lines)} line(s)")
            all_lines.extend(lines)

    output_path.parent.mkdir(parents=True, exist_ok=True)
    previous_mode = output_path.stat().st_mode if output_path.exists() else None
    temporary = output_path.with_name(f".{output_path.name}.partial")
    temporary.write_text("\n".join(all_lines) + "\n", encoding="utf-8")
    if previous_mode is not None:
        temporary.chmod(previous_mode & 0o7777)
    temporary.replace(output_path)
    print(f"\nWrote {len(all_lines)} line(s) to {output_path}")
    print("Review and edit this file before using it as a names_file --")
    print("see the script's module docstring (--help) for what it can't know.")


if __name__ == "__main__":
    main()
