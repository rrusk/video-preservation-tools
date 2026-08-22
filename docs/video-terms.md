# Video terms used in these guides

Use this page when a guide or report uses an unfamiliar term. The definitions
explain what the terms mean for these tools; a report's warning or score is a
reason to inspect the footage, not proof that a capture is good or bad.

## Files, formats and compression

| Term | Meaning and why it matters |
|---|---|
| Container | The file structure holding picture, sound, chapters and other information. MP4, Matroska (MKV) and AVI are containers; their extensions alone do not tell you how the picture was compressed. |
| Codec | The method used to encode and decode picture or sound. H.264, MPEG-2, DV and FFV1 are video codecs; FFV1 is lossless. AAC, AC-3 and PCM describe audio formats. Player support depends on both the container and the formats inside it. |
| Stream / track | One sequence of video, audio or other data inside a file. A video file can contain several sound tracks, for example. |
| DV / raw DV / DV-in-AVI | DV is the digital video format used by MiniDV and Digital8. A raw `.dv` stores DV frames directly; DV-in-AVI wraps them in an AVI container. Transferring an existing DV recording can copy its compressed data without encoding it again. Digitizing an analog tape to DV applies DV compression. |
| AVCHD | Advanced Video Coding High Definition, a camcorder recording format commonly stored as `.MTS` clips in an `AVCHD/BDMV/STREAM` directory. Keep the original directory structure when archiving a camera copy. |
| ISO image | A file containing a disc's filesystem and contents. A DVD-Video ISO includes the disc's video structure, rather than being a single ordinary video file. |
| Encode / re-encode / transcode | Create a new encoded representation of picture or sound. Transcoding changes the representation or settings of an existing recording. Lossy encoding may discard detail even if the dimensions stay the same. |
| Remux / stream copy | Put already-encoded streams into a container without encoding them again. The file's metadata, layout, size and modification date can change while its encoded picture and sound remain the same. |
| Lossless / lossy | Lossless compression reproduces the data fed into it exactly; lossy compression discards some information to save space. Neither restores detail already lost during recording or an earlier encode. A “lossless trim” copies the retained material without another compression loss. |
| Distribution copy / derivative | A distribution copy is made for convenient watching or sharing. A derivative is any copy made by processing a source, including a trimmed, repaired or enhanced copy. Keep the source separately. |
| CRF | Constant Rate Factor, a quality setting used here with H.264. Lower numbers generally retain more detail and make larger files; higher numbers save space with more loss. It is not a fixed bitrate or a percentage, and the same number need not give comparable results across codecs. |
| Preset | How much encoding effort to spend. For example, `slower` generally takes longer to compress video efficiently. A preset is separate from the CRF quality setting and the cleanup profile. |
| Profile | In `enhance_video.sh`, a named set of cleanup filters, such as `balanced` or `vhsdv`. A codec profile reported by `ffprobe`, such as H.264 High, instead describes encoding features a player must support. |
| Bitrate | Data per second. `Mb/s` means megabits per second; `MB` means megabytes of storage, with eight bits per byte. More bitrate generally means larger files, but does not by itself establish better quality. |

## Brightness, colour and picture shape

| Term | Meaning and why it matters |
|---|---|
| SDR / HDR | Standard Dynamic Range / High Dynamic Range. These describe brightness representation, not resolution. VHS, DV and DVD video are SDR. HD and 4K can be SDR too. HDR10, HLG and Dolby Vision are HDR formats. Upscaling does not by itself make SDR into HDR. |
| Tone mapping | Converting brightness and colours from one display range to another, commonly HDR to SDR. Merely encoding an HDR file as H.264 or changing its colour labels does not perform that conversion. |
| SD / HD | Standard definition / high definition: picture resolution. Typical tape captures here store 720×480 (NTSC) or 720×576 (PAL); HD examples include 1280×720 and 1920×1080. SD is not an abbreviation for SDR. |
| Luma / chroma / YUV | Luma (`Y`) represents picture brightness; chroma (`U` and `V`, often called Cb and Cr) represents colour differences. A luma measurement examines brightness rather than the full colour picture. |
| Chroma subsampling: 4:2:0, 4:2:2, 4:1:1 | Store colour at lower resolution than brightness to save data. 4:2:0 reduces colour resolution horizontally and vertically; 4:2:2 halves it horizontally; 4:1:1 quarters it horizontally. NTSC DV uses 4:1:1. `yuv420p` is a pixel format using 4:2:0. Converting to a denser format does not recover lost colour detail. |
| Colour metadata: BT.601, BT.709, SMPTE 170M | Standards and labels that help interpret video colours. BT.601 concerns standard-definition digital video; BT.709 is commonly used for HD, and SMPTE 170M describes NTSC standard-definition colour. A label correction tells a player how to interpret existing values; it does not itself convert the picture. |
| Aspect ratio / SAR / DAR | Aspect ratio is width relative to height. SAR (Sample Aspect Ratio, also called pixel aspect ratio here) describes one pixel's displayed shape; DAR (Display Aspect Ratio) describes the whole displayed picture. A 720×480 DV frame can display as 4:3 because its pixels are not square. |
| Clipping / headroom | Clipping cuts off brightness or sound values at a limit, losing distinctions beyond it. Headroom is room below that limit. Darkening clipped highlights does not restore their missing detail. |
| Gamma | A brightness adjustment mainly affecting midtones. A gamma change is different from adding the same brightness offset to every pixel. |
| Head-switching noise / bottom mask | Head-switching noise is the disturbed band often visible at the bottom of an analog tape capture. A bottom mask covers selected rows with black; it does not reconstruct them. |
| Overscan | The picture edges a television hides. A defect outside the usual visible area may become visible when the whole stored picture is shown on a computer. |

## Motion, timing and capture equipment

| Term | Meaning and why it matters |
|---|---|
| Frame / field / interlaced / progressive | A frame is a stored picture. An interlaced frame contains two fields: alternating rows usually recorded at different moments. Progressive video presents complete pictures instead. |
| Deinterlace / field order | Deinterlacing turns fields into complete pictures. Field order says which field came first: TFF means top-field-first, BFF bottom-field-first. The wrong order can make motion jump backward and forward. `bwdif` is the FFmpeg deinterlacing filter used by several tools here. |
| Frame rate / field rate / cadence / fps | `fps` means frames per second; cadence describes their timing pattern. Field-rate deinterlacing makes a full picture for each field, retaining its moment of motion. For NTSC DV, “30fps” and “60fps” in options and filenames mean about 29.97 and 59.94; PAL is normally 25 frames or 50 fields per second. |
| NTSC / PAL | Analog television systems, also used here as shorthand for the associated digital dimensions and timing: normally 720×480 at about 29.97 interlaced frames per second for NTSC, and 720×576 at 25 for PAL. |
| Keyframe / GOP / snapping | A keyframe lets decoding start without earlier pictures. A GOP (Group of Pictures) is a sequence of compressed pictures that depends on a keyframe. Copying video without re-encoding may require moving a cut to a keyframe; the guides call that snapping. |
| Timestamp / PTS / timecode | A timestamp places data on a timeline. PTS (Presentation Timestamp) says when a picture or audio packet should play. A tape's timecode is a separate recorded position label; it need not equal a player's elapsed time or the original recording date. |
| A/V sync / offset / drift | A/V means audio/video. Sync is the timing relationship between sound and picture. An offset is a time difference; drift is a difference that changes during playback. In comparisons, an offset can instead describe the timing between two videos. |
| Passthrough / capture chain | Passthrough lets a camcorder convert an external analog signal to DV without recording it to its own tape. The capture chain is the complete path: playback machine, connections, converters and computer. |
| TBC / DNR | Time Base Corrector / Digital Noise Reduction. A TBC corrects timing instability that can make tape pictures wobble; a line TBC and a full-frame synchronizer solve different timing problems. DNR reduces picture noise, sometimes at the cost of motion trails or detail. Neither recovers clipped highlights. |
| Composite / S-Video | Analog video connections. Composite combines brightness and colour in one signal; S-Video keeps them separate. The connector alone does not determine capture quality. |

## Sound and quality reports

| Term | Meaning and why it matters |
|---|---|
| PCM / AAC / AC-3 / downmix | PCM (Pulse-Code Modulation) stores uncompressed sound here; AAC (Advanced Audio Coding) and AC-3 (Dolby Digital) are compressed audio formats. A downmix combines channels, such as surround sound into stereo left and right. Converting the audio format alone need not reduce the channel count. |
| Sample rate / kHz | How many audio samples occur per second. 48 kHz means 48,000 samples per second in each channel. It is different from bitrate, which measures storage per second. |
| RMS / peak / dBFS | RMS (Root Mean Square) measures average signal level over a time window; peak is the highest level reached. dBFS means decibels relative to digital full scale: 0 dBFS is the ceiling, and negative numbers are below it. |
| dB / MHz / luma bandwidth | Decibels (dB) express a ratio; interpret them according to the reported measurement. Megahertz (MHz) means millions of cycles per second. Luma bandwidth describes how much fine horizontal brightness detail a recording can carry; it is not file bitrate. |
| AFM / Hi-Fi audio | Audio Frequency Modulation, used for analog Video8/Hi8 sound. VHS Hi-Fi also uses frequency modulation. Noise or channel imbalance can help identify places to listen, but a measurement alone does not identify a faulty head. |
| Histogram / YAVG / YMAX / YDIF | A histogram counts pixels at each brightness level. FFmpeg's `signalstats` reports average brightness (`YAVG`), maximum brightness (`YMAX`) and change from the previous frame (`YDIF`). Motion and scene cuts can raise YDIF without a tape defect. |
| Dropout / dropped frame | A dropout is a brief loss or disturbance of the tape signal, often affecting part of a picture. A dropped frame is a missing whole picture. A tool's dropout flag is only a candidate for review. |
| PSNR / PSNRf / SSIM / VMAF | Picture-comparison measures: Peak Signal-to-Noise Ratio, an inter-field PSNR measure, Structural Similarity, and Video Multi-Method Assessment Fusion. Higher usually means closer to the chosen reference under that measure. They do not prove that footage looks better or that an original capture is defect-free. |
| SI | Spatial Information, a measure of changes between nearby pixels used to find footage with fine-detail activity. Noise can raise it too, so it is not a sharpness or quality score by itself. |

## Files kept with a video or processing job

| Term | Meaning and why it matters |
|---|---|
| Stem | A filename without its final extension: the stem of `tape.dv` is `tape`. `<stem>` in a documented path is a placeholder to replace. |
| Sidecar / annotations | Companion files beside a video, often in `tape.annotations/`, holding chapter marks, glitch notes or alignment data. Keep them with the video. |
| Contact sheet | A page of thumbnail pictures from a video or a day's clips, useful for browsing footage without playing every file. |
| Metadata / provenance / manifest | Metadata describes a file, such as dates, colour labels or chapters. Provenance records where it came from and what was done to it. A manifest lists a processing job's inputs, settings and outputs. |
| Hash / checksum | A fingerprint calculated from bytes. Matching hashes support byte-for-byte identity of what was hashed; hashing a whole file and hashing just its video stream answer different questions. |
| JSON / TSV / OGM chapters | JSON is a structured text format used for settings and records. TSV is a table with tabs between columns. OGM chapter files are text lists using `CHAPTER01=...` and `CHAPTER01NAME=...`; these tools can also accept the simpler title-and-time lists shown in the chapter guide. |
| Dry run / preflight | A dry run shows the plan without doing the main operation; some tools still write planning reports. Preflight checks and displays inputs, settings and outputs before work begins. |

For the actual commands, start with [video processing](../video_processing/README.md),
[capture quality checks](../capture/QualityChecks/README.md), or
[chapter editing](../chapters/README.md).
