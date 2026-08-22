# Synthetic media fixtures

Generate the fixtures from the repository root:

```console
./tests/fixtures/generate_fixtures.sh
```

The command creates `tests/fixtures/generated/` containing:

| File | Purpose |
|---|---|
| `progressive.mp4` | 60-frame H.264/AAC stereo source for probing, remuxing, comparison, and chapter tests |
| `progressive.mkv` | The same 60 frames in Matroska, for remuxing tools that take MKV input |
| `interlaced.mpg` | 30-frame interlaced MPEG-2/MP2 stereo program stream for DVD-oriented probing and transcoding smoke tests |
| `interlaced_long.mpg` | 150-frame interlaced MPEG-2/MP2 stream spanning ten GOPs, for GOP-boundary tools that cannot act on a single-GOP file |
| `ntsc.dv` | 30-frame NTSC DV stream with stereo PCM audio for DV probing, playback, splitting, trimming, and comparison tests |
| `chapters.ogm.txt` | Two valid OGM chapter entries spanning the progressive fixture |
| `chapter_names.txt` | Plain-text names corresponding to those entries |
| `.complete` | Marker written only after every media file passes codec, channel, and frame-count validation |

These fixtures contain generated test patterns and tones only. They contain no
recordings or personal metadata.

Container-reported durations need not be exact integers. In particular,
MPEG-PS timestamps can include muxing offsets. Tests that need exact bounds
should use the documented video frame counts rather than rounded container
duration.

Example non-destructive checks:

```console
./probe_video.py tests/fixtures/generated/progressive.mp4
./probe_video.py tests/fixtures/generated/interlaced.mpg
./probe_video.py tests/fixtures/generated/ntsc.dv
./compare/compare_dv_data.sh \
    tests/fixtures/generated/ntsc.dv tests/fixtures/generated/ntsc.dv
```

Every fixture is byte-identical across runs, so a checksum taken on one machine
is meaningful on another. Matroska needs explicit bitexact output to reach that,
because it otherwise stores a random SegmentUID and a writing date.

The generated directory is ignored by Git. Regenerate it instead of committing
the binary files; this keeps repository history small while preserving an exact
recipe for producing test inputs. The `.complete` marker names the fixture-set
version, and the functional suite refuses to run against a stale set rather than
reporting misleading failures.
