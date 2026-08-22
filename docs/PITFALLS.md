# Pitfalls and lessons

Failures that were expensive to diagnose here and are general enough to recur
anywhere. `SCRIPT_CONVENTIONS.md` says what to do; this says what has gone
wrong and why it was hard to see.

Each entry is here because it was reproduced, not because it is theoretically
possible. What they share is that none announces itself: the script keeps
running, or stops without saying why, and the output looks fine.

## bash

- **`declare -A NAME` with no `=()` looks unset under `set -u` if no key is
  ever assigned.** `${#NAME[@]}` on a declared-but-empty associative array
  triggers "unbound variable" even though the array itself is valid. Always
  declare as populated-empty: `declare -A NAME=()`. One `declare` can introduce
  several names, and `declare -A A=() B` leaves only the second exposed.

- **A bare `return` inside a function inherits the exit status of whatever ran
  immediately before it.** If the function communicates its result via globals
  rather than its own exit status, and is called as a plain statement rather
  than inside `if`/`while`, a bare `return` after a failing test can silently
  kill the entire script under `set -e`, with no error message. Use an explicit
  `return 0` for every early exit in such a function.

- **An assignment adopts the exit status of the command substitution it
  reads.** `dur=$(ffprobe ...)` is a failure when ffprobe fails, and under
  `set -e` it ends the script — on exactly the damaged input the surrounding
  check exists to describe. Where an empty result is a legitimate outcome, say
  so with `|| true` and handle the empty value.

- **An `EXIT` trap installed as a *function* hands its return status to the
  script.** `trap cleanup EXIT`, where `cleanup` ends in a test that is false,
  makes a completely successful run exit non-zero. These cleanups usually end
  in "remove the temporary file if there is one", which is false precisely on
  the successful path. Capture `local status=$?` on entry and `return "$status"`
  at the end. An inline `trap '...' EXIT` command does not have this problem —
  bash discards its status — so the two forms are not interchangeable.

- **A loop that prints a total count up front and then iterates can leave a
  silently truncated, count-mismatched output** if one iteration throws partway
  through. Wrap each iteration's own work in its own error handling so a single
  bad record does not drop everything after it.

- **Validate or default numeric values pulled from external command output**
  before any arithmetic touches them. A parser that normally prints a number
  can print nothing at all when it fails in a way its own guards do not cover,
  and an empty value reaching `[[ x -eq 0 ]]` is a shell error rather than a
  handled unknown.

- **awk's bare `print` reformats a number through `OFMT`, which defaults to
  `%.6g` -- six SIGNIFICANT digits, not six decimal places.** The fractional
  precision it keeps therefore shrinks as the value grows, and only *computed*
  values are affected: a field or variable passed through untouched prints
  verbatim, so the same line is safe until someone adds arithmetic to it.
  Measured on a timestamp: `6362.799767` prints `6362.8` (0.000233s, 0.007
  NTSC frames), while `12345.649999` prints `12345.6` -- 0.05s, about 1.5
  frames, enough to select a different frame.

  Use `printf "%.6f"` for any value that will be used as a time, and keep the
  format explicit even where the value currently passes through untouched.

- **A function whose last command is a bare test returns that test's status --
  which is right for a predicate and wrong for everything else.** `[[ ! -s
  "$f" ]] && { echo error; exit 1; }` as the final line of a non-predicate
  function returns 1 on the *successful* path, and under `set -e` the caller
  dies with no message.

  This is the same trap as the bare-`return` and `EXIT`-trap entries above, in
  the form that appears when working code is refactored into a function:
  harmless inline, a failure the moment it is wrapped. Use an `if` block, or
  end with an explicit `return 0`. A predicate whose callers consume its
  status as a truth value is the deliberate case and needs no change.

- **A source guard on `main()` does not make a script sourceable.** The usual
  `if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi` only stops `main`
  from running. Top-level argument parsing above it still executes at source
  time and typically exits before any function is defined, so tests that source
  the file to reach a helper get nothing. Two consequences worth checking
  together: put a `return 0` guard above the top-level code, and put
  `set -euo pipefail` *below* it, or sourcing leaves errexit set in the caller's
  shell.

- **`find "$dir" -maxdepth 1 -name '*pattern*'` matches `$dir` itself.** A
  leftover-file check written this way reports a leftover that never existed
  whenever the search root's own name matches the pattern -- which it often
  does, since both tend to be named after the same thing. Use `-mindepth 1`.

## Untrusted input into embedded interpreters

- **Never string-interpolate a variable directly into a Python `-c` source
  string or an awk `BEGIN` block.** A value containing a single quote (Python)
  or an unbalanced paren plus a call to `system()` (awk) is arbitrary code
  execution, not just a formatting bug. Pass values as `sys.argv` arguments or
  `awk -v` variables instead. This applies to command-line arguments and to
  anything read back from another tool.

- **Don't use a delimiter that can legally appear in the data being packed**
  (for example `:` in a path) to pack multiple fields into one string. Use
  something that provably cannot appear, such as a tab.

## Verification that verifies nothing

- **A tolerance wide enough to accept both outcomes proves neither.** A seam
  check accepting "the sum of the pieces, or one less" looks careful, but when
  the pieces already contain a compensating extra frame it admits the correct
  result *and* the broken one, and reports both as clean. Before widening a
  bound, name the two outcomes it must distinguish and confirm it still
  separates them.

- **A test whose fixture cannot reach the failing range passes for the wrong
  reason.** Every media fixture in this suite is a few seconds long, while the
  tools run on hour-long tapes, so magnitude-dependent timestamp bugs cannot
  be exposed here at all. The error such a bug produces is usually sub-frame
  at ordinary four-digit timestamps and only reaches frame scale near five
  integer digits, so a short fixture shows nothing and a moderately long one
  still shows too little.

  Test the decision or the arithmetic directly -- as a sourceable function
  with unit cases at real magnitudes -- rather than trusting an end-to-end run
  that is structurally blind to it.

- **Only one branch of an environment-dependent decision may be reachable with a
  particular fixture and toolchain.** The recovery path for behaviour the
  current fixture and toolchain do not exhibit cannot be reached end to end at
  all, and it is precisely the path another environment will need. Extract the
  decision into a pure function and test its branches directly.

## Generated files

- **`mktemp` creates its file 0600.** Staging an artefact with `mktemp` and
  publishing it with `mv` carries that private mode onto the published file,
  and where the target already existed it silently downgrades it. Set the mode
  on the staged file *before* the rename, so the published file is never
  briefly private; and let a failure to set it stop the publication, because
  `|| true` there produces exactly the outcome the `chmod` was added to
  prevent.

## Container metadata

- **A 2-channel PCM channel layout cannot be stored in AVI, MKV or WAV.**
  ffmpeg writes the extended header that carries a channel mask only above two
  channels, so a stereo PCM stream reads back as `channel_layout=unknown` while
  the same six-channel audio reads back as `5.1`. Absence is not difference:
  compare the channel count, and derive the layout from it when the container
  did not record one. Comparing the raw string failed a whole day of otherwise
  identical captures because one file had been re-muxed.

- **An MPEG-PS has two zeros, and a DVD recorder's audio starts at the earlier
  one.** The container starts where its first packet does (audio, 0.500 s in a
  typical recorder file); the first presented video frame comes 67-331 ms
  later, and the MP2/AC-3 encoder delay sits in that same lead. Player time --
  mpv's `time-pos`, ffmpeg's input `-ss`, the reviewed chapter marks -- counts
  from the container.

  An encode that rebases the video with `setpts=PTS-STARTPTS` counts from the
  first frame, and ffmpeg rebases the audio to the container on its own: left
  alone, the audio plays late by the lead, and a chapter mark applied verbatim
  lands late by it too.

  Move the audio by the same amount as the video (`enhance_video.sh` trims a
  leading track at the first frame, `atrim` then `asetpts=PTS-STARTPTS`), move
  marks onto the output timeline before forcing keyframes or embedding them,
  and translate a mark to an absolute PTS from the format start, not the video
  stream start. A duration comparison cannot see any of this: the audio is the
  right length either way. Compare where the audio *ends* against the source's
  last audio sample measured from the video origin.

  Even a file with the expected duration can have a visible audio lag.

- **Input-side `-ss` into an MPEG-PS can mis-time the audio after the seek.**
  Packets without a PES timestamp take extrapolated ones, and a seek that
  lands between them produced a 20 s window whose audio matched the
  sequential decode with a correlation of 0.11. Decode sequentially and cut
  with `trim`/`atrim` when the window's timing matters.

- **DV in AVI comes in two shapes, and only one of them reports its audio.** A
  type-1 AVI marks the stream `iavs` (interleaved audio/video) with the audio
  inside the DV frames; ffmpeg's demuxer unpacks it and reports a stereo audio
  stream.

  A type-2 AVI marks it `vids` and carries a separate PCM stream, whose layout
  is then subject to the limitation above. **ffmpeg can read type-1 but cannot
  write it** -- its AVI muxer always emits `vids` -- so any re-mux of a type-1
  capture silently changes shape, and the audio ends up present twice: once
  inside the DV frames, once as the separate stream. Convert to raw `.dv`
  instead when the DV-embedded audio matters, which is what `dv/dv_trim.sh`
  does with an AVI input.

## ffmpeg and process monitoring

- **`timeout -s KILL` returns 137, not 124** (124 is what plain `timeout`
  without `-s KILL` returns). Check the actual exit code your specific
  invocation produces, not the commonly-cited default.

- **`ffmpeg -i FILE` with no output specified always exits non-zero**, after
  printing the stream table you asked for. That is its normal contract, not a
  probe failure; treating it as one discards a perfectly good result.

- **ffmpeg's default progress-print interval can be too sparse for a
  stall-detector polling loop** — it may print as few as two lines across a
  30-second decode. Force `-stats_period 1` so a once-per-second polling loop
  has something to observe.

- **`concat=v=1:a=1` can duplicate a video frame at a junction.** When pieces
  are cut by time, each one's audio ends wherever the codec's framing puts it
  rather than on a video frame boundary, and the combined filter reconciles the
  mismatch by repeating a frame. Measured: three pieces totalling 42 frames
  produced 43, the third piece's first frame appearing twice, deterministically.
  Concatenating video and audio in separate chains produces the exact frame
  count and the same number of audio samples. Sample-exact input does not
  reproduce it, so a fixture built with `-shortest` or with tidy durations will
  show nothing.

- **Concat-demuxer seam behaviour is not stable enough to assume.** A
  one-frame drop at the join was recorded here as reproduced and compensated
  for; the same code path on the current fixture drops nothing, so the
  compensation publishes a DUPLICATE instead. What varies has not been
  isolated -- build, stream shape, muxing and the exact command are all
  candidates -- which is the point: measure the join rather than predicting
  it.

  Attempt it unpadded, count the result, and rebuild padded only when a drop
  is actually observed. Do not branch on the FFmpeg version string; that is a
  proxy for something not yet identified.

- **A live decode-progress check (is `time=` still advancing) is not the same
  as a wall-clock timeout.** CPU contention can slow a real, healthy decode
  without it being stuck; only "progress has not advanced for N seconds"
  reliably distinguishes a genuine stall from a slow one.

- **Don't overcorrect a timeout from one unreproduced slow event.** Keep it
  tight enough that hitting it at all means something is actually wrong. If it
  keeps recurring, find what is different about the environment when it happens
  rather than repeatedly raising the number.

- **Generic decoder error strings can be false positives at expected
  structural boundaries.** ffmpeg's "Error submitting packet to decoder" fires
  on a completely healthy multi-segment file purely from the VOB or segment
  boundary itself. Test any corruption-pattern regex against known-good
  multi-segment files before trusting it, and prefer narrow, confirmed-specific
  patterns over generic decoder-error phrases.

- **Check what each alternative in a pattern list actually matches.** A corpus
  that proves the list as a whole fires says nothing about any single branch:
  `corrupted? (frame|packet|picture)` binds the `?` to the `d` and never
  matches `corrupt frame`, and the omission stayed invisible because every test
  input was satisfied by a different alternative. Give every alternative an
  input that only it can match.
