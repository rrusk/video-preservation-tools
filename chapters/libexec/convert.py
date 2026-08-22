#!/usr/bin/env python3
"""Convert ``Title Timestamp`` text files to OGM chapter format."""

import argparse
import logging
import re
from pathlib import Path
from typing import List, Tuple, Optional
import os

__version__ = "1.0.0"

# 1. Configure Logging (Best Practice: Structure output, don't just print)
logging.basicConfig(
    level=logging.INFO,
    format="%(levelname)s: %(message)s"
)
logger = logging.getLogger(__name__)

def parse_raw_chapters(content: str) -> str:
    """
    Parses raw text content and returns OGM formatted string.
    Handles irregularities like split lines and source tags.
    """
    lines = content.split('\n')
    chapters: List[Tuple[str, str]] = []
    current_title_buffer: Optional[str] = None
    previous_position: Optional[int] = None

    # Regex: Matches optional "h:" prefix, then "mm:ss" or "m:ss" at end of line.
    # Groups: (hours_or_none, minutes, seconds)
    time_pattern = re.compile(r'(?:(\d+):)?(\d{1,2}):(\d{2})$')

    # Chapter title length limits. Warn above TITLE_WARN_LEN; hard-fail above
    # TITLE_MAX_LEN. Most players truncate display around 60 characters.
    TITLE_WARN_LEN = 60
    TITLE_MAX_LEN = 120

    for line in lines:
        line = line.strip()
        if not line:
            continue

        # Clean source-tag artifacts (e.g. leading "<...>" or similar markup)
        line = re.sub(r'^<[^>]*>\s*', '', line)

        match = time_pattern.search(line)

        if match:
            hours = int(match.group(1)) if match.group(1) is not None else 0
            minutes = int(match.group(2))
            seconds = int(match.group(3))

            if minutes >= 60 or seconds >= 60:
                raise ValueError(f"Invalid chapter timestamp: {match.group(0)!r}")

            # Format to HH:MM:SS.000
            timestamp_str = f"{hours:02}:{minutes:02}:{seconds:02}.000"

            # Extract title (everything before the timestamp)
            title_part = line[:match.start()].strip()

            if not title_part and current_title_buffer:
                # Edge Case: Line has time but no title (title was on previous line)
                title_part = current_title_buffer
                current_title_buffer = None

            if not title_part:
                raise ValueError(
                    f"Chapter at {timestamp_str} has an empty title"
                )

            position = hours * 3600 + minutes * 60 + seconds
            if previous_position is not None and position <= previous_position:
                relation = "duplicates" if position == previous_position else "precedes"
                raise ValueError(
                    f"Chapter at {timestamp_str} {relation} the previous chapter; "
                    "timestamps must be strictly increasing"
                )
            previous_position = position

            # Validate title length
            if len(title_part) > TITLE_MAX_LEN:
                raise ValueError(
                    f"Chapter title exceeds {TITLE_MAX_LEN} chars "
                    f"({len(title_part)}): {title_part!r}"
                )
            elif len(title_part) > TITLE_WARN_LEN:
                logger.warning(
                    f"Chapter title is long ({len(title_part)} chars), "
                    f"may be truncated in some players: {title_part!r}"
                )

            chapters.append((title_part, timestamp_str))
        else:
            # No timestamp found; buffer this line as the title for the next line
            current_title_buffer = line

    if current_title_buffer is not None:
        raise ValueError(
            f"Orphaned title with no timestamp: {current_title_buffer!r}. "
            "Check that every title line is followed by a line ending in [H:]MM:SS."
        )

    # Generate Output
    output_lines = []
    for i, (name, time) in enumerate(chapters, 1):
        output_lines.append(f"CHAPTER{i:02}={time}")
        output_lines.append(f"CHAPTER{i:02}NAME={name}")

    # Trailing newline required by some OGM parsers
    return "\n".join(output_lines) + "\n"

def main() -> int:
    # 2. Argument Parsing
    parser = argparse.ArgumentParser(
        description="Convert raw chapter text (Title MM:SS) to OGM format for mkvmerge.",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog="""
Input File Format Requirements:
  The script expects a text file where each line ends with a timestamp
  in 'M:SS', 'MM:SS', or 'H:MM:SS' format.

  Example Input:
    Introduction 0:00
    The Big Reveal 12:45
    Final Credits 1:02:30

  Note: If a title is on one line and the timestamp is on the next,
  the script will attempt to buffer them together.
"""
    )
    parser.add_argument(
        "input_file",
        type=Path,
        help="Path to the raw text file (e.g., source.txt)"
    )
    parser.add_argument(
        "-f", "--force",
        action="store_true",
        help="replace an existing output file",
    )
    parser.add_argument(
        "-o", "--output",
        type=Path,
        default=Path("chapters.txt"),
        help="Path to the output OGM file (default: chapters.txt)"
    )

    parser.add_argument(
        "-V", "--version", action="version",
        version=f"{os.path.basename(__file__)} {__version__}")
    args = parser.parse_args()

    # 3. Validation and Execution
    if not args.input_file.is_file():
        logger.error(f"Input file not found: {args.input_file}")
        return 2
    if args.output.resolve() == args.input_file.resolve():
        logger.error("Output must not replace the raw input file")
        return 2
    if args.output.exists() and not args.force:
        logger.error(f"Output already exists: {args.output} (use --force to replace it)")
        return 1

    try:
        # Reading with UTF-8 to handle special characters (best practice)
        content = args.input_file.read_text(encoding="utf-8")

        logger.info(f"Parsing {args.input_file}...")
        ogm_content = parse_raw_chapters(content)

        if not ogm_content:
            logger.warning("No chapters were found/parsed.")
            return 1

        args.output.parent.mkdir(parents=True, exist_ok=True)
        previous_mode = args.output.stat().st_mode if args.output.exists() else None
        temporary = args.output.with_name(f".{args.output.name}.partial")
        temporary.write_text(ogm_content, encoding="utf-8")
        if previous_mode is not None:
            temporary.chmod(previous_mode & 0o7777)
        temporary.replace(args.output)
        logger.info(f"Successfully wrote {args.output}")

    except (OSError, ValueError) as exc:
        logger.error(str(exc))
        return 1
    return 0

if __name__ == "__main__":
    raise SystemExit(main())
