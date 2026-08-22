import importlib.util
from pathlib import Path
import unittest

spec = importlib.util.spec_from_file_location('dvd_audio_timing', Path(__file__).resolve().parents[2] / 'dvd_preservation/dvd_audio_timing.py')
timing = importlib.util.module_from_spec(spec)
spec.loader.exec_module(timing)


def audio(pts, durations=None):
    durations = durations or [2880] * len(pts)
    return {'streams': [{'index': 1, 'codec_name': 'ac3', 'time_base': '1/90000', 'sample_rate': '48000'}],
            'packets': [{'stream_index': 1, 'pts': p, 'duration': d} for p, d in zip(pts, durations)]}


class AudioTimingTests(unittest.TestCase):
    def test_continuous_nonzero_start(self):
        report = timing.check(audio([47643, 50523, 53403]))
        self.assertEqual(report[0]['packets'], 3)

    def test_gap_then_duplicate_is_not_cancelled_by_matching_endpoints(self):
        with self.assertRaisesRegex(ValueError, 'not continuous'):
            timing.check(audio([47643, 53403, 53403, 56283]))

    def test_gap_is_not_silently_filled(self):
        with self.assertRaisesRegex(ValueError, 'gap/overlap'):
            timing.check(audio([47643, 50523, 56283]))

    def test_rounding_does_not_accumulate(self):
        with self.assertRaisesRegex(ValueError, 'accumulates timestamp drift'):
            timing.check(audio([47643 + 2881 * n for n in range(10)]))

    def test_one_tick_rounding_is_allowed(self):
        timing.check(audio([47643, 50524, 53403]))

    def test_non_increasing_decode_timestamps_fail(self):
        data = audio([47643, 50523])
        for packet in data['packets']:
            packet['dts'] = 47643
        with self.assertRaisesRegex(ValueError, 'non-increasing DTS'):
            timing.check(data)

    def test_relabelled_packet_durations_do_not_hide_overlap(self):
        with self.assertRaisesRegex(ValueError, 'codec frame'):
            timing.check(audio([47643, 47644], [1, 2880]))

    def test_missing_timing_fails(self):
        data = audio([47643])
        del data['packets'][0]['pts']
        with self.assertRaisesRegex(ValueError, 'missing PTS/duration'):
            timing.check(data)

    def test_silent_video_is_valid(self):
        self.assertEqual(timing.check({'streams': [], 'packets': []}), [])

    def test_all_audio_streams_are_checked(self):
        data = audio([47643, 50523])
        data['streams'].append(dict(data['streams'][0], index=2))
        data['packets'] += [{'stream_index': 2, 'pts': 47643, 'duration': 2880},
                            {'stream_index': 2, 'pts': 47643, 'duration': 2880}]
        with self.assertRaisesRegex(ValueError, 'stream 2'):
            timing.check(data)


if __name__ == '__main__':
    unittest.main()
