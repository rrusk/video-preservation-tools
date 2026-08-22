# Repair a DV capture

Run the commands in a terminal, from the repository root. Steps in a browser
page name its on-screen buttons in **bold**; a key in brackets is only a
shortcut for the same button. For repairs you have already accepted in the
preview page, **start at step 3**.

## Apply repairs from the preview page

Requires an existing [findings tree](../capture/QualityChecks/Dropouts/README.md#find-and-decide-the-damage-in-one-capture),
readable capture drives, Python 3 with NumPy and OpenCV, and FFmpeg.
Keep enough free space for one full DV copy under `~/VideoPreservation/dv_repairs`.
The paths below use the default `~/VideoPreservation` location. If you built
the findings with `--root DIR`, put that folder in place of
`~/VideoPreservation/dropout_detections` below, and add `--findings DIR` to
`apply_repairs.py plan`, `run` and `session start`.

1. **Build the previews.**

   ```bash
   python3 capture/QualityChecks/Dropouts/preview_repairs.py build --findings ~/VideoPreservation/dropout_detections --dir ~/VideoPreservation/repair_previews
   ```

   A finding you decided repair is previewed even when the rows found are in
   the overscan a television does not show: if the damage reaches lower, click
   **the repairs miss damage: measure it** on its preview, or drag over the
   rows. The build ends by naming each finding you decided on that it did not
   preview, with its time and why: decided recapture or splice with its rows
   in the overscan, or no fill can mend it (more than three frames, for
   example).

   `serve`, `REPORT.md` and the plan in step 3 name them too, and
   `left_out.tsv` in the previews folder lists every finding left out. To
   repair one, mark its damage by hand: [Mark damage the detector
   missed](#mark-damage-the-detector-missed).

2. **Review and accept repairs in the browser.**

   ```bash
   python3 capture/QualityChecks/Dropouts/preview_repairs.py serve --dir ~/VideoPreservation/repair_previews
   ```

   The page opens in the browser. Look at each frame and click **good: from
   the neighbouring frames** (`1`) or **good: from the other field** (`2`);
   only these two are applied. If neither is good, click **needs a recapture
   or splice**, **can't tell** or **nothing to repair here**. Move with **next
   →** and **← previous**; **next not reviewed ⇥** jumps to the next frame
   without a verdict, and **⇤ first** and **last ⇥** to the ends.

   The list at the bottom left chooses what is shown: **every finding**, or
   only those **not yet reviewed**. When you are done, click **finished: stop
   the page**: the command in the terminal ends (Ctrl-C in the terminal does
   the same). No blink alignment is needed. If you see damage outside the
   listed frames, use [Explore neighbouring
   frames](#mark-damage-the-detector-missed).

3. **Check the plan.** This reads the captures without changing them.

   ```bash
   python3 capture/QualityChecks/Dropouts/apply_repairs.py plan
   ```

   Progress names the tape being checked; slow checks show the current finding
   and elapsed time every five seconds. The result lists frames per tape:
   `READY` means the checks passed; `BLOCKED` means that tape cannot start.
   Follow any combined-repair or file-replacement notices. For `BLOCKED` tapes,
   rebuild the previews and review the refused frames again, or withdraw their
   accepted verdicts. Repeat the plan after resolving them.

   To inspect individual frame numbers, rows, and preview checks, add `--details`.
   The “levels from the still” value checks agreement with the accepted preview;
   it is not a repair-quality score.

4. **Repair one tape.**

   ```bash
   python3 capture/QualityChecks/Dropouts/apply_repairs.py run
   ```

   Wait for `Repaired and verified`. The tool stops after one tape and prints
   the repaired DV path, its artifacts folder, and commands to copy both back.

5. **Review, then copy back.** The run prints the review command:

   ```bash
   python3 capture/QualityChecks/Dropouts/review_repairs.py
   ```

   It plays in mpv windows, which have no buttons: everything below is a key
   pressed while the video window has the focus. It takes each repaired place
   in turn, the places to look at hardest listed first: frames two findings
   repair (marked COMBINED REPAIR on screen) and frames whose whole picture
   was re-encoded.

   For each place: its stills (original left, repaired right, repaired rows
   marked red) fit to a screen-wide window -- Right/Left step, `+`/`-` zoom,
   kept from still to still -- then the place in motion, as captured beside
   repaired, at a fifth of full speed and looping. A bar along the foot is the
   clip, each repaired frame a tick (orange where combined) and the frame
   shown a white one; on a repaired frame its rows are marked in the gap
   between the two pictures.

   `r` jumps to the next repaired frame and pauses, `.`/`,` step, `[`/`]`
   speed, `d` each field in turn. Each window says how the frame shown was
   repaired, flags combined repairs and re-encoded pictures, and lists its
   keys for the first seconds (`h` shows them again); the terminal has one
   line a place. `q` moves on, `Q` stops, `--start N` resumes at place N. With
   no arguments it reviews the tape waiting in the work folder; after copying
   back, name the artifacts folder beside the capture.

   Check for remaining damage, smearing, or doubled edges.

   When the review ends it prints how to archive the repair (the run printed
   the same): the copy commands for **both** the DV and its entire timestamped
   artifacts folder. If the capture's drive is mounted read-only, they remount
   it read-write for the copy and read-only again after. Check any replacement
   notice: copying back may replace an
   earlier `_repaired.dv`, including the source if it already has that name.

6. **Verify the archived copy** with the command printed after the copy
   commands (`apply_repairs.py run --tape TAPE`, with any custom folders the
   run was given). After verification succeeds, the working copy of the DV
   and its sidecar folder are deleted from the work folder; the copies on the
   archive drive are the ones kept. Then repair the next tape with
   the printed `run` command, and repeat steps 4–6 until it prints `Every
   tape is done.`

## Mark damage the detector missed

1. In the terminal, open the preview page with the `serve` command in step 2.
   If a preview page is already running, stop it with **finished: stop the
   page** before starting a new one.

2. Find the nearby finding and click **explore neighbouring frames** (`e`).
   Step with **← frame** / **frame →** (`[` / `]`) or **−10 frames** /
   **+10 frames**.

   You can also type a time such as `0:18:55.034` or `18:55` in **Time or
   frame**, then click **go**. A whole number means a frame number. The line
   above the picture shows its time and distance from the finding's frame.
   To return, enter that time or leave and reopen the neighbouring-frame view.

3. **Drag up or down over the damaged rows** on each affected frame. Marks
   are saved immediately, including on frames the detector did not list.
   A sideways drag pans a zoomed picture and marks nothing.

   **clear marked rows** (`x`) clears the current frame's marks. On a finding's
   own frame, these marks belong to that finding and appear in its preview.

4. **Say which field is damaged.** Use **show: whole frame | even lines |
   odd lines** (`v`) to inspect the fields separately. The damaged field has
   torn blocks; the other may be whole. You can mark rows in this view.

   The page measures how many marked lines repeat the line above in the same
   field, as a camcorder's dropout compensator does. It outlines the field it
   identifies. Check that result visually, then select **marked rows damaged
   in: both fields | even lines | odd lines** (`f`). The measurement alone
   does not select a field. Both fields is the default.

   Only single-field damage can be filled from the other field. On a finding's
   own frame, the line below the picture names the field being filled. Rows
   marked in that field can use the other-field repair; rows in the other
   field, or with no field selected, use neighbouring frames for both fields.
   A band, spike or corrupt finding with no detected field uses your selection
   after you rebuild its previews.

   Nearby frames you mark receive their own previews. They are not folded
   into the original finding or used as clean reference frames.

5. Click **return to repair preview** (`Esc`), then **finished: stop the
   page**. In the terminal, rebuild the previews and open the page again:

   ```bash
   python3 capture/QualityChecks/Dropouts/preview_repairs.py build --findings ~/VideoPreservation/dropout_detections --dir ~/VideoPreservation/repair_previews
   python3 capture/QualityChecks/Dropouts/preview_repairs.py serve --dir ~/VideoPreservation/repair_previews
   ```

   In the browser page, choose **every finding** in the list at the bottom
   left, and review the new **manual** previews and any changed existing ones.
   Marked frames are excluded from clean reference frames. A manual repair
   covers the rows you marked and nothing else on the frame, in both fields or
   in the one you said.

   Accept a good one with **good: from the neighbouring frames** or, with one
   field said, **good: from the other field**; otherwise click **needs a
   recapture or splice** or **can't tell**. Then click **finished: stop the
   page**.

6. Repeat `plan` and `run` before copying back. A verified working copy still
   waiting to be copied back is updated when its accepted repairs change;
   it is then verified again. To repair a tape already returned, use a
   [repair session](#repair-a-repaired-dv-again-repair-sessions) on its
   repaired DV.

Marking and previewing do not change the DV files. Keep the original capture as
the source for this pass; use the new working copy for the before/after review.

## Stop, resume, or fix a preview

- **Stop a run now:** Ctrl-C in the terminal. Repeat the same `run` command to resume.
- **Check progress:** `python3 capture/QualityChecks/Dropouts/apply_repairs.py status`.
- **Limit the work:** add `--tape TAPE` to both `plan` and `run`, using the
  tape name shown in the previews.
- **Missing damage in a preview:** in the browser page, click **the repairs
  miss damage: measure it** (`m`), or drag up or down over the missing rows;
  **clear marked rows** (`x`) clears a frame's marks. Click **finished: stop
  the page**, repeat steps 1–2 in the terminal, and review the updated
  previews before planning again.
- **Custom folders:** use `--findings` and `--previews` on both `plan` and `run`,
  and `--work` on `run` and `status`. Application defaults follow
  `VIDEO_PRESERVATION_ROOT` when set.

## Repair a repaired DV again (repair sessions)

A session repairs one tape from the DV you name, usually its
`_repaired.dv`, and keeps everything for that pass in its own folder under
`~/VideoPreservation/repair_sessions`: the session record, its previews and
its work copy. The findings tree is only read; its capture may be gone.

1. **Start the session.** It reads the whole DV once (about 2 minutes per
   20 GB) and finds which repairs made the file from the records beside it,
   by SHA-256 alone:

   ```bash
   python3 capture/QualityChecks/Dropouts/apply_repairs.py session start --tape TAPE --dv /archive/TAPE_repaired.dv
   ```

   It lists the layers, newest first, and every frame they repaired, and
   prints the next commands. A superseded record (a later repair made from the
   same capture) is listed as history and changes nothing. A
   `dv_replace_frames.sh` record keeps no SHA-256 of its input, so a chain
   ending in one is reported as a *legacy start*: that input's content was
   never recorded.

   The session is refused when the DV is not as any record made it (a stale
   copy, or a repair partly backed out), when a record folder that made it is
   missing, when the findings were made on a capture outside its history, and
   when another unfinished session is open on it. It is also refused when a
   later repair of the DV, made from it as it is, is beside it.

   That repair was either backed out or the DV is a stale copy, and the
   records cannot tell which. If the DV is meant to be as it is, name its
   state with `--record FOLDER` (the newest repair it should be the output of)
   or `--unrepaired`.

2. **Check decisions, then build and review previews.** If a decision needs
   changing, first open the decision page
   (`decide_dropouts_gui.py --tape TAPE`); in it, choose **every finding** in
   the list at the bottom left, go to the finding with **next →** or **last
   ⇥**, or click the position counter and type its number. Tick **repair**,
   then click **finished: stop the page**.

   Now run the two commands the session printed
   (`preview_repairs.py build --session DIR`, then `serve --dir DIR/previews`).
   Previews are drawn from the session's DV, for that tape alone; verdicts
   given on other previews do not count here. A finding decided ignore is
   not previewed, and neither is one an earlier repair of this DV already made:
   the build lists those in one line, with their times and frame numbers.

   The build names any finding you
   decided on that it did not preview, with its time and why, as in
   [step 1 above](#apply-repairs-from-the-preview-page). In the preview page,
   review as in [step 2 above](#apply-repairs-from-the-preview-page), and mark
   missed damage, and damage on those findings, as in
   [Mark damage the detector missed](#mark-damage-the-detector-missed).

3. **Check the plan:**

   ```bash
   python3 capture/QualityChecks/Dropouts/apply_repairs.py session plan --session DIR --details
   ```

   Check the input line and SHA-256, the frames to repair, and `0
   refusal(s)`. Frames an earlier layer repaired are listed and left as they
   are. If one has new damage elsewhere in the picture, build the previews
   again with `--repair-again N` (its frame number), judge it on the page,
   and add the same `--repair-again N` to `plan` and `run`. The new repair is
   then made on top, and its record keeps the frame as it was. A frame named
   in the plan with no accepted preview is listed as not repaired again.

4. **Run it:** `session run --session DIR` (with any `--repair-again`). The
   work copy must have the SHA-256 the session read at the start, or nothing
   is repaired. When the copy is verified, the run writes `copy_back.sh`
   into the session folder and prints the review command.

5. **Review, then copy back.** Read `copy_back.sh` first:

   ```bash
   bash DIR/copy_back.sh archive 2>&1 | tee DIR/copy_back_archive.log
   bash DIR/copy_back.sh mirror /mirror/folder 2>&1 | tee DIR/copy_back_mirror.log
   ```

   `archive` copies the DV and its record folder beside the capture. Its
   folder name is the one in the work folder's `state.json`. The copy ends
   with `session return`: the DV there must be the repair's output byte for
   byte, the record folder the same file for file, and that record the DV's
   newest layer. Only then is the session `returned` and the work copy
   deleted; if the copy stopped part way, run `archive` again.

   If you keep a mirror of the captures on a second drive, `mirror` then
   copies both from there to it and runs `archive-check` on the copy;
   otherwise skip it. Both use `rsync --ignore-times`: a repair keeps the
   file's size and modification time, so a plain `rsync -av` skips it. A drive
   mounted read-only is remounted read-write for the copy alone, and read-only
   again when the copy ends, fails or is stopped.

Check any archived DV, at any time:

```bash
python3 capture/QualityChecks/Dropouts/apply_repairs.py archive-check --dv /archive/TAPE_repaired.dv [--record /archive/FOLDER]
```

It passes only when the DV is exactly the output of the newest repair in its
history (and that is `--record`, when given), and every record folder in that
history is whole. When a later repair made from the DV as it is lies beside
it, it fails unless the state is named with `--record` (or `--unrepaired`): a
backed-out layer and a stale copy are the same bytes. `verify` is a different
check. It reads the file against one record, frame by frame.

It passes frames that are as that record repaired them *or as they were before
it*, and counts the latter as backed out. So it passes a partly backed-out
file, and fails a file with a later layer on top. Use `verify` to see a file's
state, and `archive-check` to accept a copy.

Undo layers newest first. `backout` reads every frame before writing any. It
writes nothing unless the file is that record's input or output, frame by
frame, and every frame to put back is kept whole in the folder. So an older
record is refused while a newer layer's repairs are in the file, and the
refusal names the layers to back out first.

Backing out the newest layer leaves the file exactly as the layer before made
it; confirm it with `archive-check --record` naming that folder. Keep every
record folder; a backed-out one is history, and a session started on the file
says so.

## After a repair: the record beside the DV

Every repair leaves a folder beside the repaired DV,
`<capture>.dv-repair_<time>/`: the record of what changed, and each changed
frame both as captured and as repaired. Keep it with the DV wherever the DV
goes. It is what lets anyone check, view or undo the repair later.

Two of these tools need nothing but those folders and the DVs beside them, so
copies of them belong in the folder with the captures, not only in this
repository:

- `dv_repair_view.py` shows every repair recorded there, as captured beside
  repaired (below, under *See what was repaired, years later*).
- `dv_repair_toggle.py` switches a repaired DV between its repairs and its
  frames as captured, and checks it (below, under *Verify or undo a completed
  repair*).

The point is that the archive explains itself. Years from now this
repository may have changed, or not be installed at all, but the captures,
their repair folders and the two programs that read them stay together. Each
program needs only Python 3 (the viewer also tkinter and FFmpeg) and reads
only the folder it is given. With none given, the toggle uses the folder you
run it from. The viewer uses that folder when it holds repair folders, and
otherwise the folder the viewer is kept in, so
`python3 /archive/dv_repair_view.py` works from anywhere.

Copy them beside the captures, and again whenever the repository's versions
change. On a drive mounted read-only, remount it read-write first. A second
archive drive needs its own copies, and `cmp` says whether a copy is
current:

```bash
cp -p capture/QualityChecks/Dropouts/dv_repair_view.py \
      capture/QualityChecks/Dropouts/dv_repair_toggle.py /archive/
cmp capture/QualityChecks/Dropouts/dv_repair_view.py /archive/dv_repair_view.py
```

Name the two programs, and what they are for, in a README beside the
captures, so whoever finds the folder knows what they are.

<details>
<summary>Verify or undo a completed repair</summary>

The old frames are one level inside the timestamped artifacts folder:

```text
tape.dv-repair_TIMESTAMP/
  original/                 original DV frames (rollback data)
  repaired/                 replacement DV frames
  stills/                   original left / repaired right
  repair_record.json        frame locations and checksums
  source_frames.sha256.gz   original checksum for every frame
```

Keep this entire folder beside the repaired DV. The original full capture,
previews, and working `state.json` are not needed for rollback. If the archive
moves to another drive, pass its current paths to the commands below.

```bash
python3 capture/QualityChecks/Dropouts/apply_repairs.py verify --dv /archive/tape_repaired.dv --record /archive/tape.dv-repair_TIMESTAMP
```

To undo **all** repairs recorded in that folder, mount the DV's drive writable
and run:

```bash
python3 capture/QualityChecks/Dropouts/apply_repairs.py backout --dv /archive/tape_repaired.dv --record /archive/tape.dv-repair_TIMESTAMP
```

`backout` changes that DV in place. Add `--frame N` to undo just one frame;
repeat the option for more frames. Return the archive drive to read-only after.
Undoing all recorded repairs restores the capture used for that run byte for byte.
The tool writes each saved original frame back at its recorded position and
checks every frame against the saved checksums. If the input already contained
older repairs, undo multiple runs in reverse order, using each run's own folder.

To switch back and forth instead (the frames as captured for now, the repairs
again later), keep a copy of `capture/QualityChecks/Dropouts/dv_repair_toggle.py`
beside the captures. It needs only Python 3 and each DV's sidecar folder, not
this repository:

```bash
cd /archive
python3 dv_repair_toggle.py status                    # each repaired DV here: REPAIRED, ORIGINAL or MIXED
python3 dv_repair_toggle.py toggle tape_repaired.dv   # to the other state, in place; asks y or n first
python3 dv_repair_toggle.py verify tape_repaired.dv   # reads every frame against the record
```

`original` and `repaired` put the DV in the state named. A switch writes only
the recorded frames, so it takes seconds; `verify` reads the whole file. The DV
keeps its name and modification time, each switch is logged in the sidecar
folder's `backout.json`, and nothing is written if any recorded frame is
neither as captured nor as repaired. Records made by `dv_replace_frames.sh`
hold no per-frame checksums and are listed but not switched; a later
`apply_repairs.py` run made from the same capture supersedes them.

A DV repaired more than once has a record per layer, so name the one to switch
with `--record`. An older layer is switched only when every frame a later
layer changed is as that older layer's input had it. In practice that means
switching the later layers to `original` first, newest first. Until then the
switch is refused, names those layers, and writes nothing. Only the recorded
frames are read, so it still takes seconds.

</details>

<details>
<summary>See what was repaired, years later</summary>

Keep a copy of `capture/QualityChecks/Dropouts/dv_repair_view.py` beside the
captures too. It shows every repair recorded there in a window, without this
repository. It needs Python 3 with tkinter and ffmpeg, and it only reads:

```bash
cd /archive
python3 dv_repair_view.py                              # every repaired DV here
python3 dv_repair_view.py tape_repaired.dv --at 7:19   # one DV at 0:07:19, its nearest repair chosen
python3 dv_repair_view.py --list                       # the same as text, without a window
```

The list holds each repaired DV, its repairs, and every frame repaired, by
time. Choosing a frame shows it as captured on the left and as repaired on the
right, losslessly decoded from the frames the sidecar folder keeps. Red bars
mark the rows the repair filled.

Beside the list are how the frame was repaired, what found it, and whether the
DV holds the repair now or was switched back with `dv_repair_toggle.py`.
**Previous frame** and **Next frame** step through the DV's own frames around
the repair. **Blink** shows the two pictures in one place in turn, **Even
lines** and **Odd lines** show one field alone, and **Go to** takes a time or
a frame number. **Fit window**, the default, makes the pictures as large as
the window allows (1800×1200 each, side by side, on a 4K screen) by repeating
pixels.

It never makes them smaller than the DV stores them, which would drop lines.

A frame repaired twice shows, on the left, the frame as the earlier repair left
it, and says so. The July 2002 repair, made by `dv_replace_frames.sh`, kept no
copy of the frame as captured; its left picture says so. Anything
the program does not show, such as a superseded record or a frame file its
record does not list, is named under **Not shown** and by `--list`.

</details>

<details>
<summary>What changes in the DV</summary>

Repairs run on a working copy. Only video segments affected by the fill are
replaced; audio, timecode, and other metadata retain their original bytes.
Affected video segments are re-encoded to DV. Every frame of the output is
verified, including unchanged frames. Each artifacts folder keeps the repair
record, checksums, original and repaired frames, and comparison stills.

</details>

## Replace damaged frames from another capture

Use this when a clean recapture supplies the damaged moment. This is a separate
workflow from the preview repairs above; it requires NTSC 720×480 DV.

1. **Start the interactive replacement.** Replace the paths and times below
   with the damaged moment in the original and the matching moment in the donor,
   the clean recapture that supplies the frames:

   ```bash
   dv/dv_replace_frames.sh --original /archive/tape.dv --donor /archive/recapture.dv --glitch-time 00:12:34 --donor-time 00:00:20 --mode video-only
   ```

2. **Align the pictures in the browser** and save the offset. Return to the
   terminal and follow its alignment-file prompt.
3. **Enter the first and last damaged frames**, inclusive, when prompted.
   Use the displayed centre frame and frame stepping to find the range.
4. **Check the printed repair plan and confirm the write.** The default output
   is `<original>_repaired.dv`; both inputs stay unchanged. Keep the printed
   work directory with the repair record and review preview.

`video-only` preserves the original audio and metadata. See
`dv/dv_replace_frames.sh --help` for exact frame ranges and other options.
