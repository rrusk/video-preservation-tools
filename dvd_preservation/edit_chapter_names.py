#!/usr/bin/env python3
"""edit_chapter_names.py -- Version: 1.0.0

Interactively reconcile a plain-text chapter names list against the actual
chapter count in a dvd_extract.sh "_chapters.txt" file, and fix up
individual chapter timestamps, producing a corrected, fully-named copy
ready to use directly as the <chapter_source> argument to
dvd_add_chapters.sh (no --names needed).

Problem this solves
--------------------
A names list built from a step-list image often has fewer (or more)
entries than the disc's actual chapter count, because some on-disc chapter
marks were not anticipated from the image alone (unlisted breakaway
figures, demonstration interludes, duplicate marks, etc.).  Walking the
disc/encode in order and reconciling one chapter at a time is the most
reliable way to fix this; this tool supports exactly that workflow, plus
fixing up timestamps that turn out to be wrong once you can actually see
the content (e.g. via --video):

  a)ccept  Use the next queued name for the current chapter, as-is.
  e)dit    Type corrected wording for the current chapter.  Still
           consumes the next queued name -- the list and the disc agree
           this chapter exists, just under different wording.
  i)nsert  Type a brand new name for the current chapter WITHOUT
           consuming the next queued name -- the queued name is pushed
           to the next chapter instead.  Use this when a real on-disc
           chapter has no corresponding entry anywhere in the names list.
  d)elete  Discard the next queued name WITHOUT assigning it to any
           chapter and without advancing -- the dual of insert.  Use this
           when a names-list entry (e.g. a section heading like "Bronze
           Figures") turns out not to get its own chapter mark on the
           disc.  The same chapter is then re-shown with the next
           queued name.
  t)ime    Fix the current chapter's timestamp, given either an absolute
           HH:MM:SS.mmm (in the ENCODED video's timeline -- what you
           actually see in mpv/the final output) or a +/-N delta in
           seconds.  Does not advance -- orthogonal to the name decision.
           mpv is left unchanged after this command; use [r]eseek to
           verify a delta entry, or [T] to grab the position directly.
  T)ime←   Grab mpv's current playback position and use it directly as
           the new chapter timestamp -- no typing needed.  Step to the
           title card frame in mpv, then press T.  Only available when
           --video/mpv preview is active.  During the main sequential
           walk, with a candidate name still queued, T also accepts that
           name and advances in the same keystroke -- the common case of
           "this is the right spot, use it" needs one press, not two.
           With the queue empty, or during a jump/excursion or review
           mode (where there is no accept/advance step at all), T only
           grabs the time, as before.
  o)ffset  Apply one constant time delta to a *range* of chapters at
           once (defaults: current chapter through the end).  Use this
           when one chapter needed a one-off fix (via t)ime) but every
           chapter after it carries the same small consistent drift --
           e.g. from a VOB-boundary discontinuity -- rather than fixing
           each one by hand.  Undoes as a single step regardless of how
           many chapters it touched.
  O)←Δ    Apply the delta from the most recent t/T edit to subsequent
           chapters without re-typing it.  Appears in the menu once t/T
           has been used.  Press Enter to confirm the default range
           (next chapter through end), or type a different start chapter.
           Undoes as a single u)ndo step.
  u)ndo    Undo the previous step (one level per use; use repeatedly to
           undo further back). It reverts your last edit (name,
           timestamp, etc.) as well as moving back a chapter -- it is
           not a plain navigation step, which is why it is not called
           "back".
  j)ump    Re-visit any chapter to fix its name and/or time (opens a
           small sub-menu: e/t/u/r/s, plus x to return), then return to
           where you were.
  p)rev    Shortcut for j)ump to the immediately preceding chapter --
           the common case of "let me just check the one before this,"
           without typing its number. Same excursion as j)ump (view,
           fix if needed, x to return); only shown once at least one
           chapter has been decided. Only available during the main
           walk and in review mode -- inside an excursion itself, u)ndo
           is what steps back, since there is nothing further "before"
           a single chapter you jumped to.
  r)eseek  (Only shown when --video/mpv preview is active.) Re-seek mpv
           back to the current chapter's position with no other effect --
           use this if you scrubbed around in mpv's window looking for
           the title card and want to jump back to the chapter point.
  s)tatus  Show progress (chapters done/remaining, names queued/used).
  q)uit    Save and exit.  Progress is written to disk after every
           single action, so there is no separate "save" step and no
           data loss on Ctrl-C or terminal close.

At completion, the tool verifies that every chapter has a non-empty name
AND that the names queue was consumed exactly -- no leftover unused
names, and no chapter forced to an empty name.  Those are the two checks
requested: chapter count matches, and every chapter has a name.

Usage
-----
    ./edit_chapter_names.py <chapters_file> [names_file] [-o OUTPUT]
                             [--video PATH] [--goto N]

    <chapters_file>  dvd_extract.sh OGM chapter file (CHAPTERxx=/...NAME=
                      pairs, optionally preceded by a
                      "# CHAPTER_PTS_OFFSET=" header comment).
    [names_file]     Optional. Plain text, one chapter title per line, OR
                      another chapters file (CHAPTERxxNAME= lines are
                      auto-detected and pulled out in order) -- the
                      initial candidate queue. Need not match the
                      chapter count; that mismatch is exactly what this
                      tool resolves.

                      OMIT THIS ENTIRELY to open chapters_file directly
                      for review/editing in place: no separate names
                      source, no -o, and the filename is typed only
                      once. This is the right form once a file is
                      already fully named and you just need to fix one
                      chapter -- add a missed one with [n]ew, correct a
                      timestamp with [t]ime, fix wording with [e]dit,
                      etc. (chapters_file must have no EDITOR_STATE line
                      for this to land in review mode rather than
                      starting a fresh build against it as its own
                      names source.)
    -o OUTPUT        Path for the edited copy.
                      Default: <chapters_file_stem>_edited.txt next to
                      <chapters_file>. Ignored (chapters_file is edited
                      in place) when names_file is omitted.
    --video PATH     Optional. Launches mpv (--idle, paused, JSON IPC) and
                      seeks it to each chapter's actual position as you
                      step through, so you can see what's really there
                      instead of only its timestamp. PATH can be the raw
                      dvd_extract.sh .mpg or any dvd_transcode.sh output --
                      both share the same timeline as the chapter offset.
                      Move around freely in mpv's own window to look
                      around; the terminal prompt is unaffected. Requires
                      mpv on PATH; silently degrades to a terminal-only
                      session if mpv is missing or fails to start.
    --goto N         Jump directly to chapter N on startup, e.g. to fix
                      one chapter's timestamp without walking through
                      unrelated chapters first.  In review mode (a
                      completed file) any chapter number is allowed; while
                      still building, only an already-decided chapter can
                      be targeted, and the normal resume flow continues
                      afterward.

Resuming
--------
Progress is recorded in a single header comment line written into OUTPUT
itself:
    # EDITOR_STATE seed_idx=<N> current_chapter=<N>
On completion this line is removed, leaving an ordinary chapters file.
Re-run the tool with the *same* <names_file> and *same* -o path to resume
an interrupted session: only the resume POINTER (seed_idx/current_chapter)
is persisted in OUTPUT, not the names themselves, so <names_file> is still
read every time and must be unchanged from the original session -- editing
it mid-session will desynchronise the queue from the saved pointer.

Re-running against an already-completed OUTPUT (no EDITOR_STATE line)
reopens it for direct chapter-by-chapter review: jump, edit, time, and
offset remain available; accept/insert do not apply, since there is no
separate queue left to draw from in that mode.
"""

import argparse
import json
import os
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import time
from dataclasses import dataclass, field
from typing import List, Optional

__version__ = "1.0.0"

CHAPTER_RE = re.compile(r"^CHAPTER(\d+)=(.*)$")
NAME_RE = re.compile(r"^CHAPTER(\d+)NAME=(.*)$")
OFFSET_RE = re.compile(r"^#\s*CHAPTER_PTS_OFFSET=([0-9.]+)\s*$")
STATE_RE = re.compile(
    r"^#\s*EDITOR_STATE\s+seed_idx=(\d+)\s+current_chapter=(\d+)\s*$"
)


class MpvController:
    """Thin wrapper around mpv's JSON IPC socket, used to seek mpv to each
    chapter's position as you step through them so you can actually see
    what's on screen rather than only its raw timestamp.

    Entirely optional: if mpv is not on PATH, fails to start, or the
    socket never appears, every method here degrades to a no-op and the
    editor continues working exactly as it does without --video.

    The video file passed in does not need to be dvd_transcode.sh's final
    output -- dvd_extract.sh's raw .mpg shares the same timeline (it is a
    byte-level VOB concatenation with nothing trimmed), and any
    dvd_transcode.sh output shares it too (encoding never shifts start time
    or duration).  Point --video at whichever is fastest for you to have
    open; the same offset-adjusted seek time is correct for all of them.
    """

    def __init__(self, video_path: str):
        self.proc: Optional[subprocess.Popen] = None
        self.sock: Optional[socket.socket] = None
        self.socket_path: Optional[str] = None
        self.input_conf_path: Optional[str] = None
        self.help_lua_path: Optional[str] = None

        mpv_bin = shutil.which("mpv")
        if not mpv_bin:
            print("[WARN] mpv not found on PATH -- continuing without video preview.")
            return

        self.socket_path = tempfile.mktemp(
            suffix=".sock", prefix="edit_chapter_names_mpv_"
        )
        with tempfile.NamedTemporaryFile(
            mode="w", suffix=".conf", prefix="edit_chapter_names_input_",
            delete=False, encoding="utf-8"
        ) as input_conf:
            self.input_conf_path = input_conf.name
            input_conf.write(
                "SPACE cycle pause\n"
                "LEFT seek -5\nRIGHT seek 5\n"
                "DOWN seek -60\nUP seek 60\n"
                "Shift+PGDWN seek -600\nShift+PGUP seek 600\n"
                ", frame-back-step\n. frame-step\n"
                "h script-message edit-chapters-toggle-help\n"
                "q quit\n"
            )
        with tempfile.NamedTemporaryFile(
            mode="w", suffix=".lua", prefix="edit_chapter_names_help_",
            delete=False, encoding="utf-8"
        ) as help_lua:
            self.help_lua_path = help_lua.name
            help_lua.write(r'''
local help_visible = false
mp.register_script_message("edit-chapters-toggle-help", function()
    help_visible = not help_visible
    if help_visible then
        mp.set_osd_ass(1280, 720, [[{\an7\pos(20,20)\fs24\bord2}
Space pause | arrows seek | Shift+PgDn/PgUp 10min | ,/. frame\N
h hide help | q quit]])
    else
        mp.set_osd_ass(1280, 720, "")
    end
end)
''')
        try:
            # stdin/stdout/stderr are all detached from the controlling
            # terminal -- this is what prevents mpv's own terminal input
            # handling from fighting with this script's input() calls for
            # keystrokes.  It does not affect keyboard control of mpv's
            # actual video window, which is handled by the window manager,
            # not this process's stdio.
            self.proc = subprocess.Popen(
                [
                    mpv_bin,
                    "--idle=yes",
                    "--pause",
                    "--no-input-default-bindings",
                    "--osc=no",
                    f"--input-conf={self.input_conf_path}",
                    f"--script={self.help_lua_path}",
                    f"--input-ipc-server={self.socket_path}",
                    video_path,
                ],
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
        except OSError as exc:
            print(
                f"[WARN] Could not start mpv ({exc}) -- "
                "continuing without video preview."
            )
            self.proc = None
            self.close()
            return

        if not self._wait_for_socket():
            print(
                "[WARN] mpv did not open its IPC socket in time -- "
                "continuing without video preview."
            )
            self.close()
            return

        try:
            self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            self.sock.settimeout(2)
            self.sock.connect(self.socket_path)
        except OSError as exc:
            print(
                f"[WARN] Could not connect to mpv ({exc}) -- "
                "continuing without video preview."
            )
            self.sock = None

        if self.sock and not self._wait_for_file_loaded():
            print(
                "[WARN] mpv did not finish loading the file in time -- "
                "continuing without video preview."
            )
            self.close()
            return

        if self.sock:
            print(f"[INFO] mpv video preview active ({video_path}).")

    def _wait_for_socket(self, timeout: float = 5.0) -> bool:
        deadline = time.time() + timeout
        while time.time() < deadline:
            if os.path.exists(self.socket_path):
                return True
            if self.proc.poll() is not None:
                return False  # mpv exited before the socket appeared
            time.sleep(0.05)
        return False

    def _wait_for_file_loaded(self, timeout: float = 30.0) -> bool:
        """Block until mpv reports a valid duration for the loaded file.
        Without this, a seek sent immediately after connecting can race
        mpv's own file-loading and silently land at 0 -- a real risk on
        large DVD-sourced .mpg files, not just small clips."""
        deadline = time.time() + timeout
        while time.time() < deadline:
            reply = self._send(["get_property", "duration"])
            if reply and reply.get("error") == "success" and reply.get("data"):
                return True
            time.sleep(0.1)
        return False

    @property
    def available(self) -> bool:
        if self.sock is None:
            return False
        if self.proc is not None and self.proc.poll() is not None:
            return False
        return True

    def _send(self, command: list):
        if not self.available:
            return None
        try:
            payload = json.dumps({"command": command}) + "\n"
            self.sock.sendall(payload.encode("utf-8"))
            buf = b""
            while True:
                chunk = self.sock.recv(4096)
                if not chunk:
                    return None
                buf += chunk
                for line in buf.split(b"\n"):
                    if not line.strip():
                        continue
                    obj = json.loads(line)
                    if "error" in obj:
                        return obj
                buf = b""
        except (OSError, socket.timeout, json.JSONDecodeError):
            return None

    def seek(self, seconds: float) -> None:
        self._send(["seek", seconds, "absolute+exact"])

    def get_time_pos(self) -> Optional[float]:
        """Return mpv's current playback position in seconds, or None if
        the query fails (e.g. no file loaded, IPC error)."""
        reply = self._send(["get_property", "time-pos"])
        if reply and reply.get("error") == "success":
            data = reply.get("data")
            if data is not None:
                return float(data)
        return None

    def show_chapter_label(self, text: str, duration_ms: int = 4000) -> None:
        self._send(["show-text", text, duration_ms])

    def close(self) -> None:
        if self.sock:
            self._send(["quit"])
            try:
                self.sock.close()
            except OSError:
                pass
            self.sock = None
        if self.proc:
            try:
                self.proc.wait(timeout=2)
            except subprocess.TimeoutExpired:
                self.proc.terminate()
                try:
                    self.proc.wait(timeout=2)
                except subprocess.TimeoutExpired:
                    self.proc.kill()
                    self.proc.wait()
        if self.socket_path and os.path.exists(self.socket_path):
            try:
                os.remove(self.socket_path)
            except OSError:
                pass
        if self.input_conf_path and os.path.exists(self.input_conf_path):
            try:
                os.remove(self.input_conf_path)
            except OSError:
                pass
        if self.help_lua_path and os.path.exists(self.help_lua_path):
            try:
                os.remove(self.help_lua_path)
            except OSError:
                pass


@dataclass
class Chapter:
    """One chapter slot. num_str preserves the original zero-padded
    chapter number text exactly (e.g. "01", "36") so it round-trips
    through edits unchanged -- chapter numbering is never recomputed."""

    num_str: str
    timestamp: str  # raw CHAPTERxx= value; mutable via the t)ime and
    # o)ffset commands, otherwise left untouched
    name: str = ""


@dataclass
class UndoEntry:
    """One undoable action. `kind` selects which fields are meaningful:
      decision    -- accept/edit/insert/delete during the main sequential
                      walk. Restores name, seed_idx, AND current_chapter
                      (undo steps back through the walk itself).
      time_and_decision -- T)ime<- during the main sequential walk, when
                      a candidate was queued: grabs mpv's position AND
                      accepts in one keystroke, so its undo restores both
                      the timestamp and the decision (name/seed_idx/
                      current_chapter) in one [u]ndo press too, rather
                      than requiring two presses for one user-facing action.
      name_only   -- a name edited via jump/--goto excursion. Restores
                      only that chapter's name; does not move
                      current_chapter, since this wasn't a step in the
                      main sequential walk.
      time_edit   -- a single chapter's timestamp adjusted via t)ime.
                      Restores only that chapter's timestamp.
      bulk_shift  -- a constant offset applied to a range via o)ffset.
                      Restores every affected chapter's timestamp in one
                      undo step.
      insert_chapter -- a brand new chapter spliced into the sequence via
                      n)ew (review mode only). Restores the original
                      chapter list verbatim -- the splice is removed and
                      every renumbered chapter after it reverts to its
                      original num_str.
    """

    kind: str
    chapter_idx: int
    prior_seed_idx: Optional[int] = None
    prior_name: Optional[str] = None
    prior_timestamp: Optional[str] = None
    prior_timestamps: Optional[List[tuple]] = None
    prior_chapters: Optional[List[Chapter]] = None


@dataclass
class Session:
    offset_comment: Optional[str]
    chapters: List[Chapter]
    seed_names: List[str]
    seed_idx: int = 0
    current_chapter: int = 1  # 1-based index into chapters
    history: List[UndoEntry] = field(default_factory=list)
    in_progress: bool = True  # False once reopened with no queue left
    mpv: Optional[MpvController] = None
    # Delta (in seconds) from the most recent t/T edit -- stored so O can
    # apply it to all subsequent chapters without the user having to
    # calculate or re-enter it.  Lives only in memory; not persisted.
    last_time_delta: Optional[float] = None
    # Which chapter that delta was measured at. Needed as its own field
    # rather than relying on current_chapter at the time O is pressed:
    # T now accepts-and-advances in the same keystroke during the main
    # walk, so by the time O is available current_chapter already points
    # one past the chapter the delta actually came from.
    last_time_delta_chapter: Optional[int] = None


def parse_names_file(path: str) -> List[str]:
    """Read the initial candidate names queue from <names_file>.

    Two input shapes are accepted:
      Plain text     One title per line (the original, common case).
      Chapters file  If any CHAPTERxxNAME= line is found anywhere in the
                     file, the file is treated as a dvd_extract.sh-style
                     chapters file instead: names are pulled out in
                     CHAPTERxx order, so an already-edited _chapters.txt
                     (this tool's own output, or one built by hand) can
                     be reused directly as the names_file without a
                     separate manual extraction step first. Lines with an
                     empty NAME= are skipped (nothing to queue), and
                     CHAPTERxx= timestamp lines are ignored entirely --
                     only the names are pulled, in chapter order.
    """
    with open(path, encoding="utf-8") as f:
        raw_lines = [line.rstrip("\n") for line in f]

    names_by_num = {}
    for line in raw_lines:
        m = NAME_RE.match(line)
        if m:
            names_by_num[int(m.group(1))] = m.group(2)

    if names_by_num:
        return [
            names_by_num[n] for n in sorted(names_by_num) if names_by_num[n].strip()
        ]

    return [line for line in raw_lines if line.strip()]


def parse_chapters_file(path: str):
    """Parse a chapters file, returning (offset_comment, chapters, state).

    state is (seed_idx, current_chapter) from an EDITOR_STATE comment, or
    None if absent (a fresh extraction, or a completed/reopened file).
    """
    offset_comment = None
    state = None
    timestamps = {}
    names = {}
    order = []

    with open(path, encoding="utf-8") as f:
        for raw_line in f:
            line = raw_line.rstrip("\n")
            if not line:
                continue
            m = OFFSET_RE.match(line)
            if m:
                offset_comment = line
                continue
            m = STATE_RE.match(line)
            if m:
                state = (int(m.group(1)), int(m.group(2)))
                continue
            if line.startswith("#"):
                continue
            m = CHAPTER_RE.match(line)
            if m and "NAME" not in line.split("=", 1)[0]:
                num_str, ts = m.group(1), m.group(2)
                timestamps[num_str] = ts
                order.append(num_str)
                continue
            m = NAME_RE.match(line)
            if m:
                num_str, name = m.group(1), m.group(2)
                names[num_str] = name
                continue

    chapters = [
        Chapter(num_str=n, timestamp=timestamps[n], name=names.get(n, ""))
        for n in order
    ]
    return offset_comment, chapters, state


def write_chapters_file(path: str, session: Session) -> None:
    """Atomic write: build the full file in a temp path, then replace --
    avoids leaving a half-written file if interrupted mid-write."""
    lines = []
    if session.offset_comment:
        lines.append(session.offset_comment)
    if session.in_progress:
        lines.append(
            f"# EDITOR_STATE seed_idx={session.seed_idx} "
            f"current_chapter={session.current_chapter}"
        )
    for ch in session.chapters:
        lines.append(f"CHAPTER{ch.num_str}={ch.timestamp}")
        lines.append(f"CHAPTER{ch.num_str}NAME={ch.name}")

    tmp_path = path + ".tmp"
    with open(tmp_path, "w", encoding="utf-8") as f:
        f.write("\n".join(lines) + "\n")
    os.replace(tmp_path, path)


def offset_seconds(offset_comment: Optional[str]) -> float:
    if not offset_comment:
        return 0.0
    m = OFFSET_RE.match(offset_comment)
    return float(m.group(1)) if m else 0.0


def ts_to_seconds(ts: str) -> float:
    h, m, s = ts.split(":")
    return int(h) * 3600 + int(m) * 60 + float(s)


def seconds_to_ts(secs: float) -> str:
    secs = max(0.0, secs)
    h = int(secs // 3600)
    secs -= h * 3600
    m = int(secs // 60)
    secs -= m * 60
    return f"{h:02d}:{m:02d}:{secs:06.3f}"


def encoded_time_str(session: Session, ch: Chapter) -> str:
    off = offset_seconds(session.offset_comment)
    if off == 0.0:
        return ""
    adjusted = seconds_to_ts(ts_to_seconds(ch.timestamp) + off)
    return f"  (in encoded video: {adjusted})"


def build_session(chapters_path: str, names_path: str) -> Session:
    offset_comment, chapters, state = parse_chapters_file(chapters_path)
    if not chapters:
        sys.exit(f"[ERROR] No CHAPTERxx= entries found in {chapters_path}")
    seed_names = parse_names_file(names_path)
    session = Session(
        offset_comment=offset_comment,
        chapters=chapters,
        seed_names=seed_names,
    )
    if state is not None:
        session.seed_idx, session.current_chapter = state
    return session


def _print_session_summary(session: Session) -> None:
    """Print a one-time summary on startup: chapter count, names queue
    size, their difference, and the PTS offset so you can verify the
    chapter file looks right before typing a single command."""
    total = len(session.chapters)
    queued = len(session.seed_names) - session.seed_idx
    remaining = total - session.current_chapter + 1
    off = offset_seconds(session.offset_comment)
    delta = queued - remaining

    print(f"       Chapters in file : {total}")
    if session.in_progress:
        print(f"       Names in queue   : {len(session.seed_names)}"
              f"  ({queued} remaining from current position)")
        if delta == 0:
            print(
                "       Balance          : OK  "
                "(queue matches remaining chapters exactly)"
            )
        elif delta > 0:
            print(f"       Balance          : +{delta}  "
                  f"(queue has {delta} more name(s) than remaining chapters -- "
                  f"expect {delta} d)elete(s))")
        else:
            print(f"       Balance          : {delta}  "
                  f"(queue is short {-delta} name(s) -- "
                  f"expect {-delta} i)nsert(s))")
    if off:
        print(f"       PTS offset       : +{off:.6f}s  "
              f"(chapter timestamps shift by this much in the encoded video)")


def load_or_resume(output_path: str, chapters_path: str, names_path: str) -> Session:
    if not os.path.exists(output_path):
        print(f"[INFO] Starting new session -> {output_path}")
        session = build_session(chapters_path, names_path)
        _print_session_summary(session)
        return session

    offset_comment, chapters, state = parse_chapters_file(output_path)
    if not chapters:
        sys.exit(f"[ERROR] {output_path} exists but has no chapters in it.")

    if state is not None:
        seed_idx, current_chapter = state
        seed_names = parse_names_file(names_path)
        print(f"[INFO] Resuming session from {output_path}")
        print(
            f"       (chapter {current_chapter}/{len(chapters)}, "
            f"{seed_idx}/{len(seed_names)} name(s) already consumed)"
        )
        session = Session(
            offset_comment=offset_comment,
            chapters=chapters,
            seed_names=seed_names,
            seed_idx=seed_idx,
            current_chapter=current_chapter,
        )
        _print_session_summary(session)
        return session

    print(f"[INFO] {output_path} is already complete -- reopening for review.")
    print("       (jump/edit available; no queue to accept/insert against)")
    session = Session(
        offset_comment=offset_comment,
        chapters=chapters,
        seed_names=[],
        seed_idx=0,
        current_chapter=1,
        in_progress=False,
    )
    _print_session_summary(session)
    return session


def current_candidate(session: Session) -> Optional[str]:
    if session.seed_idx < len(session.seed_names):
        return session.seed_names[session.seed_idx]
    return None


def current_label(session: Session) -> str:
    """The name that would currently be shown/sought for the chapter
    being viewed -- the queued candidate while building, or the existing
    name while reviewing a completed file."""
    ch = session.chapters[session.current_chapter - 1]
    if session.in_progress:
        cand = current_candidate(session)
        return cand if cand is not None else "(no candidate -- needs a name)"
    return ch.name


def mpv_seek_to_current(session: Session) -> None:
    """Seek mpv to the chapter currently being viewed and show an on-screen
    label, without touching any other session state. Called automatically
    every time a new chapter is shown, and on-demand by the snap command
    below if you scrubbed away in mpv's window and want to jump back."""
    if not (session.mpv and session.mpv.available):
        return
    idx = session.current_chapter
    ch = session.chapters[idx - 1]
    off = offset_seconds(session.offset_comment)
    encoded = ts_to_seconds(ch.timestamp) + off
    session.mpv.seek(encoded)
    session.mpv.show_chapter_label(
        f"Chapter {idx}/{len(session.chapters)}: {current_label(session)}"
    )
    print(f"  (mpv \u2192 {seconds_to_ts(encoded)})")


def do_snap(session: Session) -> None:
    """Re-seek mpv to the current chapter's position on demand, with no
    other effect -- use this after scrubbing around in mpv's window to
    look for the title card, to jump back to the chapter point itself."""
    if not (session.mpv and session.mpv.available):
        print("  (no mpv video preview active)")
        return
    mpv_seek_to_current(session)
    print("  (snapped mpv back to the current chapter)")


def print_chapter_prompt(session: Session, review_display: Optional[bool] = None) -> None:
    """review_display controls whether this shows the chapter's existing
    name (review-style) or the next queued candidate (build-style).
    Defaults to mirroring session.in_progress (the normal case: build
    mode shows candidates, a fully-complete file shows existing names).
    Bounded mid-build review (--review-from) passes True explicitly --
    the file overall is still in_progress, but the chapter being viewed
    is already-decided territory, so it must show its real name, not
    session's unrelated real queue position."""
    if review_display is None:
        review_display = not session.in_progress
    total = len(session.chapters)
    idx = session.current_chapter
    ch = session.chapters[idx - 1]
    print("")
    print(f"--- Chapter {idx}/{total} ---")
    print(f"  Timestamp: {ch.timestamp}{encoded_time_str(session, ch)}")
    if idx > 1:
        prev = session.chapters[idx - 2]
        print(f"  Previous (ch.{idx - 1}): {prev.name!r}")
    if not review_display:
        cand = current_candidate(session)
        if cand is not None:
            print(f"  Candidate name (next in queue): {cand!r}")
        else:
            print("  Candidate name: (queue empty -- type a name to insert)")
    else:
        print(f"  Current name: {ch.name!r}")

    mpv_seek_to_current(session)


def menu_options(session: Session, review_display: Optional[bool] = None) -> str:
    """See print_chapter_prompt for review_display's meaning."""
    if review_display is None:
        review_display = not session.in_progress
    has_mpv = bool(session.mpv and session.mpv.available)
    has_delta = session.last_time_delta is not None
    time_opts = ["[t]ime", "[T]\u2190mpv"] if has_mpv else ["[t]ime"]
    offset_opts = ["[o]ffset", "[O]\u2190\u0394"] if has_delta else ["[o]ffset"]
    if review_display:
        total = len(session.chapters)
        nav = "[Enter]\u2192next" if session.current_chapter < total else "[Enter]\u2192next(end)"
        opts = [nav]
        if session.current_chapter > 1:
            opts.append("[p]rev")
        opts += ["[e]dit"] + time_opts + offset_opts + ["[n]ew", "[u]ndo", "[j]ump"]
        if has_mpv:
            opts.append("[r]eseek")
        opts += ["[s]tatus", "[q]uit"]
        return "  ".join(opts)
    cand = current_candidate(session)
    opts = []
    if cand is not None:
        opts.append("[a]ccept")
        opts.append("[d]elete")
    build_time_opts = (
        ["[t]ime", "[T]\u2190mpv+accept"] if (has_mpv and cand is not None) else time_opts
    )
    opts += ["[e]dit", "[i]nsert"] + build_time_opts + offset_opts
    if has_mpv:
        opts.append("[r]eseek")
    opts += ["[u]ndo"]
    if session.current_chapter > 1:
        opts.append("[p]rev")
    opts += ["[j]ump", "[s]tatus", "[q]uit"]
    return "  ".join(opts)


def prompt_text(label: str) -> str:
    while True:
        text = input(f"  {label}: ").strip()
        if text:
            return text
        print("  (name cannot be empty)")


def do_accept(session: Session) -> None:
    cand = current_candidate(session)
    ch = session.chapters[session.current_chapter - 1]
    session.history.append(
        UndoEntry(
            kind="decision",
            chapter_idx=session.current_chapter,
            prior_seed_idx=session.seed_idx,
            prior_name=ch.name,
        )
    )
    ch.name = cand
    session.seed_idx += 1
    session.current_chapter += 1


def do_edit(session: Session, jump: bool = False) -> None:
    """Edit the current chapter's name. During the main sequential walk
    (jump=False) this is a queue decision like accept/insert. During a
    jump/--goto excursion (jump=True) it only changes the name -- the
    queue and current_chapter are left alone, since an excursion is a
    detour, not a step in the walk."""
    ch = session.chapters[session.current_chapter - 1]
    new_name = prompt_text("New name")
    old_name = ch.name
    old_seed_idx = session.seed_idx
    ch.name = new_name
    if jump:
        session.history.append(
            UndoEntry(
                kind="name_only", chapter_idx=session.current_chapter,
                prior_name=old_name,
            )
        )
        return
    if session.in_progress and current_candidate(session) is not None:
        session.seed_idx += 1
    session.history.append(
        UndoEntry(
            kind="decision",
            chapter_idx=session.current_chapter,
            prior_seed_idx=old_seed_idx,
            prior_name=old_name,
        )
    )
    session.current_chapter += 1


def do_insert(session: Session) -> None:
    ch = session.chapters[session.current_chapter - 1]
    new_name = prompt_text("New (inserted) name")
    session.history.append(
        UndoEntry(
            kind="decision",
            chapter_idx=session.current_chapter,
            prior_seed_idx=session.seed_idx,
            prior_name=ch.name,
        )
    )
    ch.name = new_name
    # seed_idx intentionally NOT advanced: the queued candidate, if any,
    # is pushed to the next chapter.
    session.current_chapter += 1


def do_delete(session: Session) -> bool:
    """Discard the current candidate name from the queue without
    assigning it to any chapter and without advancing -- the dual of
    insert.  Use when a queued name (e.g. a section heading like "Bronze
    Figures") turns out not to correspond to any real chapter on the
    disc.  Returns False (no-op) if the queue is already empty."""
    cand = current_candidate(session)
    if cand is None:
        print("  (queue is already empty -- nothing to delete)")
        return False
    ch = session.chapters[session.current_chapter - 1]
    # current_chapter intentionally NOT advanced: nothing was assigned to
    # it, so the same chapter is re-shown with the next queued candidate.
    session.history.append(
        UndoEntry(
            kind="decision",
            chapter_idx=session.current_chapter,
            prior_seed_idx=session.seed_idx,
            prior_name=ch.name,
        )
    )
    session.seed_idx += 1
    return True


def parse_time_input(raw: str, current_encoded: float) -> Optional[float]:
    """Parse a t)ime command's input as a new ENCODED-video time, in
    seconds. Accepts either:
      +N.NNN / -N.NNN   a delta relative to the current encoded time
      HH:MM:SS(.mmm)    an absolute encoded-video timestamp
    Returns None if the input could not be parsed as either form."""
    raw = raw.strip()
    if not raw:
        return None
    if raw[0] in "+-":
        try:
            return current_encoded + float(raw)
        except ValueError:
            return None
    if ":" not in raw:
        return None
    try:
        return ts_to_seconds(raw)
    except (ValueError, IndexError):
        return None


def do_time_edit(session: Session) -> None:
    """Adjust the current chapter's raw timestamp directly, specified in
    terms of the ENCODED video's timeline (what you actually see in mpv
    or the final output) -- the offset is subtracted back out
    automatically to get the underlying raw CHAPTERxx= value. Does not
    advance current_chapter: orthogonal to the name-decision flow, so
    whatever you were about to do with the name is unaffected."""
    ch = session.chapters[session.current_chapter - 1]
    off = offset_seconds(session.offset_comment)
    current_encoded = ts_to_seconds(ch.timestamp) + off
    print(f"  Current: raw {ch.timestamp}  |  encoded {seconds_to_ts(current_encoded)}")
    raw = input(
        "  New encoded-video time (HH:MM:SS.mmm, or +/-secs delta): "
    ).strip()
    if not raw or raw.lower() in ("q", "quit", "cancel"):
        print("  (cancelled)")
        return
    new_encoded = parse_time_input(raw, current_encoded)
    if new_encoded is None:
        print("  (could not parse -- try HH:MM:SS.mmm or +12.5 / -3)")
        return
    new_raw_ts = seconds_to_ts(new_encoded - off)
    session.history.append(
        UndoEntry(
            kind="time_edit",
            chapter_idx=session.current_chapter,
            prior_timestamp=ch.timestamp,
        )
    )
    session.last_time_delta = new_encoded - current_encoded
    session.last_time_delta_chapter = session.current_chapter
    ch.timestamp = new_raw_ts
    print(f"  Updated: raw {new_raw_ts}  |  encoded {seconds_to_ts(new_encoded)}")
    sign = "+" if session.last_time_delta >= 0 else ""
    print(f"  Delta: {sign}{session.last_time_delta:.3f}s  "
          f"(press [O] to apply this to subsequent chapters)")
    print("  (mpv is unchanged -- use [r]eseek to verify if you entered a delta)")


def do_grab_time(session: Session) -> None:
    """Read mpv's current playback position and use it directly as the
    new encoded-video time for this chapter -- no typing needed.
    Step to the title card frame in mpv, then press T."""
    if not (session.mpv and session.mpv.available):
        print("  (no mpv video preview active -- use [t]ime to enter manually)")
        return
    new_encoded = session.mpv.get_time_pos()
    if new_encoded is None:
        print("  (could not read position from mpv -- is a file loaded?)")
        return
    ch = session.chapters[session.current_chapter - 1]
    off = offset_seconds(session.offset_comment)
    old_encoded = ts_to_seconds(ch.timestamp) + off
    new_raw_ts = seconds_to_ts(new_encoded - off)
    session.history.append(
        UndoEntry(
            kind="time_edit",
            chapter_idx=session.current_chapter,
            prior_timestamp=ch.timestamp,
        )
    )
    session.last_time_delta = new_encoded - old_encoded
    session.last_time_delta_chapter = session.current_chapter
    ch.timestamp = new_raw_ts
    sign = "+" if session.last_time_delta >= 0 else ""
    print(f"  \u2190 mpv: encoded {seconds_to_ts(new_encoded)}")
    print(f"  Updated: raw {new_raw_ts}  |  encoded {seconds_to_ts(new_encoded)}")
    print(f"  Delta: {sign}{session.last_time_delta:.3f}s  "
          f"(press [O] to apply this to subsequent chapters)")


def do_apply_last_delta(session: Session) -> None:
    """Apply the delta from the most recent t/T edit to all subsequent
    chapters in one step.  The default range is the chapter after the
    current one through the end; type a different start chapter to
    adjust.  Useful when one chapter needed a one-off correction and
    you can see that the same drift affects everything that follows."""
    if session.last_time_delta is None:
        print("  (no previous t/T delta recorded -- use [t] or [T] first)")
        return
    delta = session.last_time_delta
    sign = "+" if delta >= 0 else ""
    total = len(session.chapters)
    source_chapter = session.last_time_delta_chapter or session.current_chapter
    default_start = min(source_chapter + 1, total)
    print(f"  Last delta: {sign}{delta:.3f}s")
    raw = input(
        f"  Apply to chapters {default_start}-{total}? "
        f"[Enter=confirm  n=cancel  or type a different start chapter]: "
    ).strip()
    if raw.lower() in ("n", "no", "q", "quit", "cancel"):
        print("  (cancelled)")
        return
    if raw == "" or raw.lower() in ("y", "yes"):
        start = default_start
    elif raw.isdigit():
        start = int(raw)
        if not (1 <= start <= total):
            print(f"  (must be between 1 and {total})")
            return
    else:
        print("  (could not parse -- cancelled)")
        return

    affected = session.chapters[start - 1:]
    prior = [(start + i, ch.timestamp) for i, ch in enumerate(affected)]
    for ch in affected:
        ch.timestamp = seconds_to_ts(ts_to_seconds(ch.timestamp) + delta)
    session.history.append(
        UndoEntry(
            kind="bulk_shift",
            chapter_idx=session.current_chapter,
            prior_timestamps=prior,
        )
    )
    print(
        f"  Applied {sign}{delta:.3f}s to chapters {start}-{total} "
        f"({len(affected)} chapter(s)).  Use [u]ndo to revert all at once."
    )


def do_bulk_offset(session: Session) -> None:
    """Apply one constant time delta to a *range* of chapters' raw
    timestamps in a single step. Use this when one chapter needed a
    one-off correction (fixed via t)ime) but every chapter after it
    carries the same small consistent drift -- e.g. from a VOB-boundary
    discontinuity -- rather than editing each one individually.
    Reversible as a single undo step regardless of how many chapters it
    touched."""
    total = len(session.chapters)
    start_raw = input(
        f"  Apply offset starting at chapter (1-{total}) "
        f"[default: current = {session.current_chapter}]: "
    ).strip()
    if start_raw.lower() in ("q", "quit", "cancel"):
        print("  (cancelled)")
        return
    start = int(start_raw) if start_raw.isdigit() else session.current_chapter
    if not (1 <= start <= total):
        print(f"  (must be a number from 1 to {total})")
        return
    end_raw = input(
        f"  ...through chapter (1-{total}) [default: {total}, to the end]: "
    ).strip()
    if end_raw.lower() in ("q", "quit", "cancel"):
        print("  (cancelled)")
        return
    end = int(end_raw) if end_raw.isdigit() else total
    if not (start <= end <= total):
        print(f"  (end must be between {start} and {total})")
        return
    delta_raw = input("  Offset to apply, in seconds (+/-N.NNN): ").strip()
    if not delta_raw or delta_raw.lower() in ("q", "quit", "cancel"):
        print("  (cancelled)")
        return
    try:
        delta = float(delta_raw)
    except ValueError:
        print("  (could not parse a number)")
        return
    if delta == 0:
        print("  (zero offset -- nothing to do)")
        return

    affected = session.chapters[start - 1:end]
    prior = [(start + i, ch.timestamp) for i, ch in enumerate(affected)]
    for ch in affected:
        ch.timestamp = seconds_to_ts(ts_to_seconds(ch.timestamp) + delta)

    session.history.append(
        UndoEntry(
            kind="bulk_shift",
            chapter_idx=session.current_chapter,
            prior_timestamps=prior,
        )
    )
    sign = "+" if delta > 0 else ""
    print(
        f"  Applied {sign}{delta:.3f}s to chapters {start}-{end} "
        f"({len(affected)} chapter(s))."
    )
    print(f"  Use [j]ump to chapter {start} (or others in range) to verify.")


def do_new_chapter(session: Session) -> None:
    """Splice a brand new chapter into the sequence, given its timestamp
    (in the ENCODED video's timeline, same convention as t)ime), and
    renumber every existing chapter from that point on.

    Review-mode only: this exists for the case the rest of the tool
    doesn't otherwise cover -- a real on-disc chapter mark that has no
    corresponding entry anywhere in the names list AND was missed
    entirely during the original walk-through (discovered later, e.g.
    by noticing "Figure 14" is absent between "Figure 13" and "Figure
    15"). i)nsert handles a missing chapter encountered *during* the
    walk, where the queue itself is still live and pushing it forward
    by one is enough; this command handles the same problem after the
    fact, when the file is already complete and every later chapter's
    number has to shift by one to make room.

    The new chapter's position is found by comparing its timestamp
    against the existing chapters', so it does not need to be the last
    one entered -- it slots in wherever it belongs chronologically.
    """
    total = len(session.chapters)
    off = offset_seconds(session.offset_comment)
    raw_ts = input(
        "  New chapter's encoded-video time (HH:MM:SS.mmm): "
    ).strip()
    if not raw_ts or raw_ts.lower() in ("q", "quit", "cancel"):
        print("  (cancelled)")
        return
    if ":" not in raw_ts:
        print("  (could not parse -- expected HH:MM:SS.mmm)")
        return
    try:
        new_encoded = ts_to_seconds(raw_ts)
    except (ValueError, IndexError):
        print("  (could not parse -- expected HH:MM:SS.mmm)")
        return
    new_raw_ts = seconds_to_ts(new_encoded - off)

    # Find the insertion index: after the last existing chapter whose
    # (offset-adjusted) time is <= the new one. insert_at is a 0-based
    # index into session.chapters.
    insert_at = 0
    for i, ch in enumerate(session.chapters):
        if ts_to_seconds(ch.timestamp) + off <= new_encoded:
            insert_at = i + 1
        else:
            break

    if 0 < insert_at < total:
        before, after = session.chapters[insert_at - 1], session.chapters[insert_at]
        print(f"  Will insert between chapter {insert_at} ({before.name!r})")
        print(f"                    and chapter {insert_at + 1} ({after.name!r}).")
    elif insert_at == 0:
        print(f"  Will insert as the new chapter 1, before {session.chapters[0].name!r}.")
    else:
        print(f"  Will insert as the new last chapter, after {session.chapters[-1].name!r}.")

    new_name = prompt_text("New chapter's name")

    confirm = input("  Confirm insert? [Enter=yes  n=cancel]: ").strip().lower()
    if confirm in ("n", "no", "q", "quit", "cancel"):
        print("  (cancelled)")
        return

    prior_chapters = [Chapter(c.num_str, c.timestamp, c.name) for c in session.chapters]
    prior_current = session.current_chapter
    session.history.append(
        UndoEntry(
            kind="insert_chapter",
            chapter_idx=session.current_chapter,
            prior_chapters=prior_chapters,
        )
    )

    new_chapter = Chapter(num_str="", timestamp=new_raw_ts, name=new_name)
    session.chapters.insert(insert_at, new_chapter)
    renumber_chapters(session.chapters)

    # The chapter being viewed before this command shifts up by one
    # position if the new chapter was spliced in at or before its old
    # position (0-based insert_at <= prior_current's 0-based index).
    if insert_at <= prior_current - 1:
        session.current_chapter = prior_current + 1

    new_num = session.chapters[insert_at].num_str
    print(f"  Inserted as chapter {new_num}/{len(session.chapters)} "
          f"at encoded time {seconds_to_ts(new_encoded)}.")
    print("  All following chapters were renumbered. Use [j]ump to spot-check.")


def renumber_chapters(chapters: List[Chapter]) -> None:
    """Reassign num_str sequentially from 1, preserving the original
    zero-padding width (matching the digit count of the largest chapter
    number) so e.g. 82 chapters keeps two-digit numbers throughout, even
    after an insert pushes the count to 83."""
    width = max(2, len(str(len(chapters))))
    for i, ch in enumerate(chapters, start=1):
        ch.num_str = f"{i:0{width}d}"


def do_back(session: Session) -> bool:
    if not session.history:
        print("  (nothing to undo)")
        return False
    entry = session.history.pop()
    if entry.kind == "decision":
        session.chapters[entry.chapter_idx - 1].name = entry.prior_name
        session.seed_idx = entry.prior_seed_idx
        session.current_chapter = entry.chapter_idx
        print(f"  (reverted decision on chapter {entry.chapter_idx} --"
              f" back to {'queue empty' if entry.prior_name == '' else f'name {entry.prior_name!r}'})")
    elif entry.kind == "time_and_decision":
        session.chapters[entry.chapter_idx - 1].name = entry.prior_name
        session.chapters[entry.chapter_idx - 1].timestamp = entry.prior_timestamp
        session.seed_idx = entry.prior_seed_idx
        session.current_chapter = entry.chapter_idx
        print(f"  (reverted T's timestamp and accept on chapter {entry.chapter_idx})")
    elif entry.kind == "name_only":
        session.chapters[entry.chapter_idx - 1].name = entry.prior_name
        print(f"  (reverted name on chapter {entry.chapter_idx})")
    elif entry.kind == "time_edit":
        session.chapters[entry.chapter_idx - 1].timestamp = entry.prior_timestamp
        print(f"  (reverted timestamp on chapter {entry.chapter_idx})")
    elif entry.kind == "bulk_shift":
        for idx, ts in entry.prior_timestamps:
            session.chapters[idx - 1].timestamp = ts
        print(
            f"  (reverted bulk offset affecting "
            f"{len(entry.prior_timestamps)} chapter(s))"
        )
    elif entry.kind == "insert_chapter":
        session.chapters[:] = entry.prior_chapters
        session.current_chapter = entry.chapter_idx
        print("  (reverted inserted chapter; renumbering undone)")
    return True


def run_excursion(session: Session, target: int, return_to: int) -> None:
    """Nested mini-session at chapter `target`: edit its name and/or
    timestamp, snap mpv, check status -- then return view focus to
    `return_to` when done. Shared by interactive jump and --goto, in both
    build and review mode.

    An excursion target is always an already-decided chapter (do_jump
    restricts target to 1..current_chapter-1 during a build), so it must
    display that chapter's real name, not session's current queue
    candidate -- which belongs to a completely different chapter. Pass
    review_display=True unconditionally for this reason, regardless of
    whether the file overall is still in_progress."""
    session.current_chapter = target
    while True:
        print_chapter_prompt(session, review_display=True)
        has_delta = session.last_time_delta is not None
        opts = ["[e]dit name", "[t]ime"]
        if session.mpv and session.mpv.available:
            opts += ["[T]\u2190mpv", "[r]eseek"]
        opts += ["[o]ffset"]
        if has_delta:
            opts.append("[O]\u2190\u0394")
        opts += ["[u]ndo", "[s]tatus", "[x] done, return"]
        print(f"  {'  '.join(opts)}")
        raw = input("> ").strip()
        cmd = raw.lower()
        if cmd in ("e", "edit"):
            do_edit(session, jump=True)
        elif raw == "T":
            do_grab_time(session)
        elif cmd in ("t", "time"):
            do_time_edit(session)
        elif raw == "O":
            do_apply_last_delta(session)
        elif cmd in ("o", "offset"):
            do_bulk_offset(session)
        elif cmd in ("u", "undo"):
            do_back(session)
        elif cmd in ("r", "snap", "reseek"):
            do_snap(session)
        elif cmd in ("s", "status"):
            print_status(session)
        elif cmd in ("x", "done", "return"):
            break
        else:
            print("  (unrecognised command)")
    session.current_chapter = return_to


def do_jump(session: Session, target: Optional[int] = None) -> None:
    total = len(session.chapters)
    limit = total if not session.in_progress else session.current_chapter - 1
    if limit < 1:
        print("  (no earlier chapters to jump to yet)")
        return
    if target is None:
        raw = input(f"  Jump to chapter (1-{limit}): ").strip()
        if not raw.isdigit() or not (1 <= int(raw) <= limit):
            print(f"  (must be a number from 1 to {limit})")
            return
        target = int(raw)
    elif not (1 <= target <= limit):
        print(f"  (chapter {target} is out of range 1-{limit})")
        return
    run_excursion(session, target, session.current_chapter)


def print_status(session: Session) -> None:
    total = len(session.chapters)
    print("")
    if session.in_progress:
        done = session.current_chapter - 1
        print(f"  Chapters decided : {done}/{total}")
        total_names = len(session.seed_names)
        print(f"  Names consumed   : {session.seed_idx}/{total_names}")
        print(f"  Names remaining  : {total_names - session.seed_idx}")
    else:
        print(f"  Review mode -- {total} chapter(s), all already named.")
        print(f"  Currently viewing chapter {session.current_chapter}.")


def finalize(session: Session, output_path: str) -> bool:
    """Run end-of-session validation. Returns True if clean."""
    print("")
    print("=" * 50)
    print("  Verification")
    print("=" * 50)
    ok = True

    empty = [c.num_str for c in session.chapters if not c.name.strip()]
    if empty:
        ok = False
        print(f"  [FAIL] {len(empty)} chapter(s) with no name: {', '.join(empty)}")
    else:
        print(f"  [OK]   All {len(session.chapters)} chapters have a name.")

    if session.in_progress:
        leftover = len(session.seed_names) - session.seed_idx
        if leftover > 0:
            ok = False
            print(f"  [FAIL] {leftover} unused name(s) left in the queue:")
            for n in session.seed_names[session.seed_idx:]:
                print(f"           {n!r}")
            print("         Likely an extra chapter was inserted that")
            print("         shouldn't have been, or a name that should")
            print("         have been deleted (e.g. an unused section")
            print("         heading) was accepted/edited instead.")
        elif leftover < 0:
            ok = False
            print("  [FAIL] Internal error: consumed more names than exist.")
        else:
            print("  [OK]   Names queue fully consumed, none left over.")

    session.in_progress = False
    write_chapters_file(output_path, session)

    print("")
    if ok:
        print(f"  All checks passed. {output_path} is ready to use directly")
        print("  as <chapter_source> for dvd_add_chapters.sh (no --names needed).")
    else:
        print(f"  {output_path} was written, but needs another look -- re-run")
        print("  this tool against it to jump to and fix the issues above.")
    print("=" * 50)
    return ok


def run_interactive(session: Session, output_path: str) -> None:
    total = len(session.chapters)
    try:
        while session.in_progress and session.current_chapter <= total:
            print_chapter_prompt(session)
            print(f"  {menu_options(session)}")
            raw = input("> ").strip()
            cmd = raw.lower()

            if cmd in ("a", "accept") and current_candidate(session) is not None:
                do_accept(session)
            elif cmd in ("d", "delete") and current_candidate(session) is not None:
                do_delete(session)
            elif cmd in ("e", "edit"):
                do_edit(session)
            elif cmd in ("i", "insert"):
                do_insert(session)
            elif raw == "T":
                history_depth_before = len(session.history)
                do_grab_time(session)
                if current_candidate(session) is not None:
                    do_accept(session)
                    # T-then-accept is one user-facing action; merge the
                    # two entries it just pushed (time_edit, then
                    # decision) into one, so a single [u]ndo fully
                    # undoes it instead of requiring two presses with
                    # the first one printing nothing (the decision kind
                    # reverts current_chapter and the name silently
                    # between presses, which looked like "back doesn't
                    # work" -- it was working, just split across two
                    # presses with no feedback on the first).
                    if len(session.history) == history_depth_before + 2:
                        decision_entry = session.history.pop()
                        time_entry = session.history.pop()
                        session.history.append(
                            UndoEntry(
                                kind="time_and_decision",
                                chapter_idx=decision_entry.chapter_idx,
                                prior_seed_idx=decision_entry.prior_seed_idx,
                                prior_name=decision_entry.prior_name,
                                prior_timestamp=time_entry.prior_timestamp,
                            )
                        )
            elif cmd in ("t", "time"):
                do_time_edit(session)
            elif raw == "O":
                do_apply_last_delta(session)
            elif cmd in ("o", "offset"):
                do_bulk_offset(session)
            elif cmd in ("u", "undo"):
                do_back(session)
            elif cmd in ("j", "jump"):
                do_jump(session)
            elif cmd in ("p", "prev"):
                if session.current_chapter <= 1:
                    print("  (already at the first chapter)")
                    continue
                do_jump(session, target=session.current_chapter - 1)
            elif cmd in ("r", "snap", "reseek"):
                do_snap(session)
                continue
            elif cmd in ("s", "status"):
                print_status(session)
                continue
            elif cmd in ("q", "quit"):
                write_chapters_file(output_path, session)
                print(f"\n[INFO] Saved progress to {output_path}. Re-run to resume.")
                return
            else:
                print("  (unrecognised command)")
                continue

            write_chapters_file(output_path, session)

        if session.in_progress and session.current_chapter > total:
            finalize(session, output_path)
        elif not session.in_progress:
            run_review_mode(session, output_path, total)
    except (EOFError, KeyboardInterrupt):
        write_chapters_file(output_path, session)
        print(f"\n[INFO] Interrupted -- progress saved to {output_path}.")
        print("       Re-run the same command to resume.")


def run_review_mode(session: Session, output_path: str, total: int) -> None:
    # Reopened review mode: walk chapter by chapter (Enter/[p]rev), jump
    # straight to one, edit it (name and/or time), or check status/quit.
    # Free navigation to any chapter is allowed here -- there is no
    # resume point to protect.
    while True:
        total = len(session.chapters)
        print_chapter_prompt(session, review_display=True)
        print(f"  {menu_options(session, review_display=True)}")
        raw = input("> ").strip()
        cmd = raw.lower()
        if raw == "":
            if session.current_chapter < total:
                session.current_chapter += 1
            else:
                print("  (already at the last chapter)")
        elif cmd in ("p", "prev"):
            if session.current_chapter > 1:
                session.current_chapter -= 1
            else:
                print("  (already at the first chapter)")
        elif cmd in ("e", "edit"):
            do_edit(session, jump=True)
            write_chapters_file(output_path, session)
        elif raw == "T":
            do_grab_time(session)
            write_chapters_file(output_path, session)
        elif cmd in ("t", "time"):
            do_time_edit(session)
            write_chapters_file(output_path, session)
        elif raw == "O":
            do_apply_last_delta(session)
            write_chapters_file(output_path, session)
        elif cmd in ("o", "offset"):
            do_bulk_offset(session)
            write_chapters_file(output_path, session)
        elif cmd in ("n", "new"):
            do_new_chapter(session)
            write_chapters_file(output_path, session)
        elif cmd in ("u", "undo"):
            do_back(session)
            write_chapters_file(output_path, session)
        elif cmd in ("j", "jump"):
            raw = input(f"  Jump to chapter (1-{total}): ").strip()
            if raw.isdigit() and 1 <= int(raw) <= total:
                run_excursion(session, int(raw), session.current_chapter)
                write_chapters_file(output_path, session)
            else:
                print(f"  (must be a number from 1 to {total})")
        elif cmd in ("r", "snap", "reseek"):
            do_snap(session)
        elif cmd in ("s", "status"):
            print_status(session)
        elif cmd in ("q", "quit"):
            print("\n[INFO] No changes pending beyond what is already saved.")
            return
        else:
            print("  (unrecognised command)")


def main() -> None:
    parser = argparse.ArgumentParser(
        description=(
            "Interactively reconcile a chapter names list against a\n"
            "dvd_extract.sh chapters file, or open an already-named chapters\n"
            "file directly for review/editing."
        ),
        epilog="""\
examples:
  # First pass: reconcile a names list against the extracted chapters,
  # writing the result to video_chapters_edited.txt
  ./edit_chapter_names.py video_chapters.txt names.txt

  # Same, but watch mpv seek to each chapter as you step through
  ./edit_chapter_names.py video_chapters.txt names.txt --video video.mkv

  # Re-open an already-fully-named file to fix one chapter in place
  # (no names_file, no -o -- edits video_chapters_edited.txt directly)
  ./edit_chapter_names.py video_chapters_edited.txt

  # Most common fix-up case: some chapters in an edited file are landing
  # on the wrong frame -- step through with mpv to see each one and
  # correct its timestamp with [t]ime/[T]ime<-
  ./edit_chapter_names.py video_chapters_edited.txt --video video.mkv

  # Jump straight to chapter 12 of a completed file to fix its timestamp
  ./edit_chapter_names.py video_chapters_edited.txt --goto 12

  # Re-run the exact same command used originally, but restart the names
  # queue from chapter 1 instead of resuming where you left off -- e.g.
  # to re-walk and double-check everything from the start. Behaves
  # exactly like a brand new run; whatever names are already saved in
  # video_chapters_edited.txt just gets overwritten again as you go.
  ./edit_chapter_names.py video_chapters.txt names.txt --restart
""",
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    parser.add_argument(
        "chapters_file",
        help="dvd_extract.sh OGM chapter file to edit.",
    )
    parser.add_argument(
        "names_file",
        nargs="?",
        default=None,
        help="Plain text names list, or another chapters file to pull "
        "names from (CHAPTERxxNAME= lines are auto-detected and used in "
        "order). Omit this entirely to open chapters_file directly for "
        "review/editing in place -- the common case once a file is "
        "already fully named and you just need to fix one chapter "
        "(e.g. [n]ew, [t]ime, [e]dit) -- no -o needed, and the filename "
        "is only typed once.",
    )
    parser.add_argument(
        "-o", "--output",
        help="Path for the edited copy. Default: <chapters_file_stem>"
        "_edited.txt next to chapters_file. Ignored (chapters_file is "
        "edited in place) when names_file is omitted.",
    )
    parser.add_argument(
        "--video",
        metavar="PATH",
        help="Video file to seek with mpv as you step through chapters "
        "(the raw dvd_extract.sh .mpg, or any dvd_transcode.sh output -- "
        "both share the same timeline). Optional; omit for a "
        "terminal-only session.",
    )
    parser.add_argument(
        "--goto",
        type=int,
        metavar="N",
        help="Jump directly to chapter N on startup -- e.g. to fix one "
        "chapter's timestamp without walking through unrelated chapters "
        "first. In review mode (a completed file) any chapter number is "
        "allowed. While still building, only an already-decided chapter "
        "(before the current resume point) can be targeted directly; "
        "the normal resume flow continues afterward.",
    )
    parser.add_argument(
        "--restart",
        action="store_true",
        help="Restart the names queue from chapter 1 instead of resuming "
        "wherever the file's saved progress left off -- e.g. to re-walk "
        "the whole file from the beginning. Behaves exactly like a fresh "
        "run: the full names_file is queued from its start, and whatever "
        "names are already saved are simply overwritten again as you "
        "walk through and re-confirm or fix them. Requires names_file "
        "(this has no effect when re-opening an already-complete file "
        "with no names_file, since that case has no queue to restart).",
    )
    parser.add_argument(
        "-V", "--version", action="version",
        version=f"{os.path.basename(__file__)} {__version__}")
    args = parser.parse_args()

    if not os.path.isfile(args.chapters_file):
        sys.exit(f"[ERROR] Chapters file not found: {args.chapters_file}")
    if args.video and not os.path.isfile(args.video):
        sys.exit(f"[ERROR] Video file not found: {args.video}")

    if args.names_file is None:
        # Single-file mode: edit chapters_file directly, in place. This
        # is just load_or_resume with chapters_file as its own output
        # target -- the same logic that already drives resume/review
        # detection, just without requiring the file to be named twice
        # plus -o to get there.
        names_file = args.chapters_file
        output_path = args.output or args.chapters_file
    else:
        if not os.path.isfile(args.names_file):
            sys.exit(f"[ERROR] Names file not found: {args.names_file}")
        names_file = args.names_file
        output_path = args.output
        if not output_path:
            stem, ext = os.path.splitext(args.chapters_file)
            output_path = f"{stem}_edited{ext}"

    session = load_or_resume(output_path, args.chapters_file, names_file)
    if args.video:
        session.mpv = MpvController(args.video)

    if args.restart:
        if args.names_file is None:
            sys.exit("[ERROR] --restart requires names_file -- there is no "
                      "queue to restart when re-opening an already-complete "
                      "file with no names_file.")
        session.current_chapter = 1
        session.seed_idx = 0
        session.in_progress = True
        session.history.clear()
        print("[INFO] Restarting from chapter 1 -- same as a fresh run."
              " Already-saved names will be overwritten as you walk"
              " through and re-confirm or fix them.")

    if args.goto is not None:
        total = len(session.chapters)
        if not (1 <= args.goto <= total):
            sys.exit(f"[ERROR] --goto {args.goto} out of range (1-{total}).")
        if session.in_progress:
            limit = session.current_chapter - 1
            if args.goto > limit:
                sys.exit(
                    f"[ERROR] --goto {args.goto} has not been reached yet "
                    f"(resume point is chapter {session.current_chapter}); "
                    f"only chapters 1-{limit} have been decided so far."
                )
            true_resume = session.current_chapter
            run_excursion(session, args.goto, true_resume)
            write_chapters_file(output_path, session)
        else:
            session.current_chapter = args.goto
            print_chapter_prompt(session)

    try:
        run_interactive(session, output_path)
    finally:
        if session.mpv:
            session.mpv.close()


if __name__ == "__main__":
    main()
