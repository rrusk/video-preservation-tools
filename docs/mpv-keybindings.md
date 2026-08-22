# mpv controls used by this repository

Workflow-oriented tools disable mpv's built-in bindings, personal
`input.conf`, and the OSC. Each tool explicitly implements the controls it
supports so an undocumented key or mouse action cannot bypass its alignment,
annotation, or navigation state.

`dv/dv_play.sh` is a general player wrapper, but it follows the same
policy with an explicitly defined subset of ordinary mpv controls.

## Shared key contract

Tools implement these standard mpv meanings wherever the operation applies:

| Key | Action |
| --- | --- |
| `Space` | Pause or resume |
| `Left` / `Right` | Seek backward or forward 5 seconds |
| `Down` / `Up` | Seek backward or forward 1 minute |
| `Shift+Page Down` / `Shift+Page Up` | Seek backward or forward 10 minutes |
| `,` / `.` | Step backward or forward one frame |
| `Page Up` / `Page Down` | Next or previous chapter-like item |
| `q` | Quit |
| `h` | Toggle the tool's concise controls on or off |

Bindings are not duplicated under legacy keys. Script-specific operations use
additional keys only when mpv has no corresponding standard operation.

## `dual_compare.sh`

Navigation operates on both aligned videos. In difference mode, `Tab` toggles
between side-by-side and difference views.

| Key | Additional action |
| --- | --- |
| `z` / `x` | Move the right video backward or forward one frame |
| `Z` / `X` | Move the right video backward or forward 2 seconds |
| `a` | Mute or unmute the focused view |
| `m` / `M` | Mute or unmute both views |
| `Tab` | Toggle side-by-side and difference views |

## `dv_annotate.sh`

Given one `.dv`, it plays alone in one window. Space, the seek keys, `t`, `h`
and the marking keys in the table below act on that window; `,` / `.` step
one frame; `a` toggles mute and `m` / `M` mute and unmute. The keys that align
or inspect against a second video (`z` / `x`, `Z` / `X`, `<` / `>`, `r`, `=`,
`S`) only say so.

Side by side with a second video, it uses the synchronized navigation and
alignment controls above, plus:

| Key | Additional action |
| --- | --- |
| `,` / `.` | Hunt the DV by one frame while leaving the MPEG frozen |
| `<` / `>` | Inspect the MPEG by one frame while leaving the DV frozen |
| `r` | Restore the MPEG position from before inspection |
| `=` | Re-synchronize using the saved offset model |
| `s` / `S` | Save the current alignment offset |
| `t` | Toggle half and normal playback speed |
| `g` | Mark a glitch at the current DV time |
| `c` | Add a chapter at the current DV time |
| `e` | Edit the title of the chapter containing the current DV time |
| `Delete` | Delete the current chapter after confirmation |
| `Page Up` / `Page Down` | Jump to the previous or next chapter |
| `h` | Toggle the complete help in the existing bottom status overlay |

During MPEG-only inspection, the standard seek keys move only the MPEG.
Resuming synchronized playback reconciles the two views.

## `chapters.sh viewer-edit`

| Key | Additional action |
| --- | --- |
| `Page Up` / `Page Down` | Next or previous chapter |
| `a` | Add a chapter at the current position |
| `r` | Rename the current chapter |
| `d` | Delete the current chapter |
| `m` | Move the chapter to the current position |

Here `m` means move, not mute.

## `view_dropout.sh`

This tool adds `s` to toggle slow/normal speed and `b` to bookmark the current
frame. It explicitly retains mpv's standard speed keys (`[`/`]`, `{`/`}`, and
Backspace) because speed inspection is part of this workflow.

## `dvd_remove_segment.sh`

| Key | Additional action |
| --- | --- |
| `i` / `o` | Mark the in/out points of a removal region |
| `c` | Clear an unfinished region |
| `d` | Delete the most recently completed region |
| `g` / `G` | Recheck the pending region |
| `Page Up` / `Page Down` | Next or previous candidate, when supplied |

## `edit_chapter_names.py --video`

The preview window implements the shared pause, seek, frame-step, help, and
quit controls. Chapter selection remains owned by the terminal editor, which
seeks the preview through mpv's IPC interface.
