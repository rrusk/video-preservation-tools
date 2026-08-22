#!/usr/bin/env python3
"""Make flash/chirp player tests with a viewing copy's exact timestamp schedule.

Creates a retimed test and a constant-clock control with identical encoded
packets. Event tables state the predicted sound-minus-picture offset. These
files contain synthetic signals, not family recordings. Record the actual
screen and speaker output to test a player; its internal A/V display is not
an output measurement.
"""
import argparse
from fractions import Fraction
import hashlib
import json
from pathlib import Path
import shutil
import struct
import sys
import tempfile

__version__ = "1.0.0"
sys.path.insert(0, str(Path(__file__).resolve().parents[1]/"lib"))


def mdat_hash(path):
    digest = hashlib.sha256()
    with open(path, "rb") as f:
        f.seek(0, 2); end = f.tell(); f.seek(0)
        while f.tell() < end:
            at = f.tell(); size, kind = struct.unpack(">I4s", f.read(8)); header = 8
            if size == 1:
                size = struct.unpack(">Q", f.read(8))[0]; header = 16
            if size < header or at+size > end:
                raise ValueError("invalid generated box")
            if kind == b"mdat":
                left = size-header
                while left:
                    block = f.read(min(left, 1 << 20)); digest.update(block); left -= len(block)
            else:
                f.seek(at+size)
    return digest.hexdigest()


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("copy", type=Path)
    parser.add_argument("--index", type=Path, required=True, help="AAUX source_index.npz")
    parser.add_argument("--picture-map", type=Path, help="integer output-picture to DV-field .npy map")
    parser.add_argument("--content-delay-samples", type=int, default=0)
    parser.add_argument("--output-dir", type=Path, required=True, help="new directory for both MP4s and event table")
    parser.add_argument("-V", "--version", action="version", version="%(prog)s "+__version__)
    args = parser.parse_args(argv)
    if args.output_dir.exists():
        parser.error(f"output directory already exists: {args.output_dir}")
    try:
        import numpy as np
        from audio_sync import run, probe, audio_stream, decode_window
        from mp4_timing import read_timing
        from mp4_retime import retime_generated
        required = ("ffmpeg", "ffprobe")
        missing = [name for name in required if shutil.which(name) is None]
        if missing:
            raise ValueError("missing required tool(s): "+", ".join(missing))
        with np.load(args.index, allow_pickle=False) as index:
            source = Path(str(index["path"])); stat = source.stat()
            if (stat.st_size, stat.st_mtime_ns) != (int(index["size"]), int(index["mtime_ns"])):
                raise ValueError("DV index source changed")
            counts = index["counts"]; rate = int(index["rate"]); system = int(index["system"])
        if rate != 48000 or system != 60:
            raise ValueError("player probe currently requires 48 kHz NTSC DV")
        tracks = read_timing(args.copy); info = probe(args.copy); audio_info = audio_stream(info)
        if audio_info["codec_name"] != "aac" or audio_info.get("profile") != "LC":
            raise ValueError("player probe requires 1024-sample AAC-LC")
        audio = next(t for t in tracks if t["type"] == "audio")
        video = next(t for t in tracks if t["type"] == "video")
        video_pts = np.sort(video["pts"])
        if abs(video_pts[0]) > 1e-8:
            raise ValueError("probe requires video starting at zero")
        mapping = np.load(args.picture_map, allow_pickle=False) if args.picture_map else np.arange(2*len(counts))
        if len(mapping) != len(video_pts) or np.any(mapping < -1) or np.any(mapping >= 2*len(counts)):
            raise ValueError("invalid or missing picture correspondence map")
        skip = round(audio["media_start"]*rate/audio["timescale"])
        n_audio = len(audio["pts"]); n_video = len(video_pts)
        n_pcm = (n_audio-1)*1024
        cumulative = np.r_[0, np.cumsum(counts, dtype=np.int64)]
        pulse_t = np.arange(1920)/rate
        pulse = .7*np.sin(2*np.pi*(1000*pulse_t+5000/(2*.04)*pulse_t**2))*np.sin(np.pi*np.arange(1920)/1919)**2
        pulse_i16 = np.rint(pulse*32767).astype("<i2")
        events = []
        for position in np.arange(5., video_pts[-1]-2., 30.):
            picture = int(np.searchsorted(video_pts, position)); field = int(mapping[picture])
            if field < 0:
                continue
            source_sample = int(cumulative[field//2]+(field%2)*(counts[field//2]//2))
            raw_sample = source_sample+args.content_delay_samples+skip
            pcm_sample = raw_sample-1024
            packet, within = divmod(raw_sample, 1024)
            if pcm_sample < 0 or pcm_sample+len(pulse) > n_pcm or packet >= n_audio:
                continue
            sound = float(audio["pts"][packet]+within/rate)
            events.append({"event":len(events)+1,"output_picture":picture,"dv_field":field,
                           "source_sample":source_sample,"pcm_sample":pcm_sample,"raw_aac_sample":raw_sample,
                           "flash_seconds":float(video_pts[picture]),"chirp_seconds":sound,
                           "predicted_error_ms":(sound-video_pts[picture])*1000})
        if not events:
            raise ValueError("copy has no usable probe events")
        args.output_dir.mkdir(parents=True)
        with tempfile.TemporaryDirectory(prefix=".probe-", dir=args.output_dir) as temp:
            work = Path(temp); wav = work/"pulses.wav"
            data_size = n_pcm*2
            with wav.open("wb") as f:
                f.write(struct.pack("<4sI4s4sIHHIIHH4sI", b"RIFF", 36+data_size, b"WAVE", b"fmt ",16,1,1,rate,rate*2,2,16,b"data",data_size))
                f.truncate(44+data_size)
                for e in events:
                    f.seek(44+e["pcm_sample"]*2); f.write(pulse_i16.tobytes())
            expression = "+".join(f"between(n\\,{e['output_picture']}\\,{e['output_picture']+2})" for e in events)
            vf = "drawtext=text='Flash and chirp timing test':fontsize=18:fontcolor=gray:x=(w-tw)/2:y=40,"
            vf += "drawbox=color=white:t=fill:enable='"+expression+"'"
            print(f"Generating {n_video} pictures, {len(events)} events; source {args.copy.name}", flush=True)
            run(["ffmpeg","-nostdin","-v","error","-f","lavfi","-i","color=c=black:s=320x240:r=60000/1001",
                 "-frames:v",str(n_video),"-vf",vf,"-an","-c:v","libx264","-preset","ultrafast","-crf","20",
                 "-bf","0","-threads","2","-pix_fmt","yuv420p","-video_track_timescale",str(video["timescale"]),
                 str(work/"video.mp4")])
            print("Encoding synthetic chirps...", flush=True)
            run(["ffmpeg","-nostdin","-v","error","-i",str(wav),"-c:a","aac","-b:a","128k",str(work/"audio.m4a")])
            control = work/"constant-clock-control.mp4"
            run(["ffmpeg","-nostdin","-v","error","-i",str(work/"video.mp4"),"-i",str(work/"audio.m4a"),
                 "-map","0:v:0","-map","1:a:0","-c","copy","-video_track_timescale",str(video["timescale"]),
                 str(control)])
            native = work/"original-timestamps.mp4"; shutil.copyfile(control,native)
            video_ticks = np.rint(video_pts*video["timescale"]).astype(np.int64)
            video_durations = np.r_[np.diff(video_ticks),round(np.median(np.diff(video_ticks)))]
            # Without an edit list, the whole audio sample table is presented.
            audio_visible = audio["edit_duration"]
            if audio_visible is None:
                audio_visible = Fraction(int(np.sum(audio["durations"]))-audio["media_start"],audio["timescale"])
            schedules = {
                "video":{"timescale":video["timescale"],"durations":video_durations,"empty":Fraction(0),
                         "media_start":0,"visible_duration":video["edit_duration"] or Fraction(int(video_ticks[-1]+video_durations[-1]),video["timescale"])},
                "audio":{"timescale":audio["timescale"],"durations":audio["durations"],
                         "empty":audio["edit_offset"]+Fraction(audio["media_start"],audio["timescale"]),
                         "media_start":audio["media_start"],"visible_duration":audio_visible}}
            retime_generated(native,schedules)
            before, after = read_timing(control), read_timing(native)
            for kind in ("audio","video"):
                actual = next(t for t in after if t["type"]==kind)["pts"]
                expected = audio["pts"] if kind=="audio" else video_pts
                if len(actual)!=len(expected) or np.max(abs(actual-expected)) > 1e-8:
                    raise ValueError(f"{kind} timestamps failed transplantation check")
            payload_hash = mdat_hash(control)
            if mdat_hash(native)!=payload_hash:
                raise ValueError("retiming changed encoded packet payloads")
            c_audio = next(t for t in before if t["type"]=="audio")
            c_video = np.sort(next(t for t in before if t["type"]=="video")["pts"])
            for e in events:
                packet,within=divmod(e["raw_aac_sample"],1024)
                e["control_predicted_error_ms"]=(c_audio["pts"][packet]+within/rate-c_video[e["output_picture"]])*1000
            validations=[]
            for e in [events[0],events[len(events)//2],events[-1]]:
                window = decode_window(native,max(0.,e["chirp_seconds"]-1),3)
                begin = window.index_at(e["chirp_seconds"]-.1)
                signal = window.audio[begin:begin+int(.25*rate)]
                corr = np.correlate(signal,pulse,"valid")
                powers=np.r_[0.,np.cumsum(signal**2)]; energy=powers[len(pulse):]-powers[:-len(pulse)]
                denom=np.sqrt(energy*np.sum(pulse**2));scores=np.divide(corr,denom,out=np.zeros_like(corr),where=denom>1e-12)
                peak=int(np.argmax(scores)); measured=float(window.times([begin+peak])[0])
                if scores[peak]<.9 or abs(measured-e["chirp_seconds"])>2/rate:
                    raise ValueError("decoded chirp disagrees with predicted timestamp")
                validations.append({"event":e["event"],"correlation":float(scores[peak]),"predicted_seconds":e["chirp_seconds"],"decoded_seconds":measured})
                raw = run(["ffmpeg","-nostdin","-v","error","-ss",f"{e['flash_seconds']:.9f}","-i",str(native),
                           "-an","-frames:v","2","-vf","scale=32:24,format=gray","-vsync","0","-f","rawvideo","-"]).stdout
                if not raw or np.frombuffer(raw,dtype=np.uint8).mean()<200:
                    raise ValueError("decoded flash missing at expected presentation time")
            for f in [control,native]:
                f.replace(args.output_dir/f.name)
        with (args.output_dir/"events.tsv").open("x") as f:
            keys=list(events[0]); f.write("\t".join(keys)+"\n")
            for e in events:f.write("\t".join(str(e[k]) for k in keys)+"\n")
        report={"tool":"make_av_sync_probe.py "+__version__,"source_copy":str(args.copy),"reference_dv":str(source),
                "source_index":str(args.index),"picture_map":str(args.picture_map) if args.picture_map else None,
                "content_delay_samples":args.content_delay_samples,"events":events,"decoded_validations":validations,
                "identical_mdat_sha256":payload_hash,"actual_player_output_measured":False,
                "sign":"negative = sound early; positive = sound late"}
        (args.output_dir/"probe.json").write_text(json.dumps(report,indent=2)+"\n")
        (args.output_dir/"README.txt").write_text(
            "Play original-timestamps.mp4 and constant-clock-control.mp4 on the target player.\n"
            "Record the actual screen and speaker together, including events near the beginning, middle and end.\n"
            "Compare the recorded flash/chirp offsets with events.tsv; player counters are not evidence of output sync.\n"
            "Keep microphone distance fixed and account for sound travel time and the recording device's own A/V offset.\n"
            "Seeking to an event tests seeking; continuous playback tests accumulated timestamp handling.\n"
            "The two MP4s have identical encoded packet payloads and different timing schedules.\n"
            "Negative error means sound early. No actual player output has yet been measured.\n")
        print(f"Verified synthetic player tests: {args.output_dir}")
        return 0
    except (OSError,ValueError,RuntimeError,KeyError,ImportError) as exc:
        print(f"[ERROR] {exc}",file=sys.stderr);return 1
    except KeyboardInterrupt:
        print("[ERROR] Interrupted; source media unchanged.",file=sys.stderr);return 130


if __name__ == "__main__":
    sys.exit(main())
