import copy
from pathlib import Path
import sys
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'dvd_preservation'))
import dvd_boundary_repair as repair


def fixtures():
    streams = [{'index': 1, 'codec_name': 'ac3', 'sample_rate': '48000', 'time_base': '1/90000'}]
    a = {'streams': streams, 'packets': [{'pts': 9000+i*2880 if i<4 else 1000+(i-4)*2880} for i in range(12)]}
    b = copy.deepcopy(a)
    for i, p in enumerate(b['packets']):
        p['pts'] = 9000+i*2880+(7200 if i>=5 else 0)
    vs = [{'codec_name': 'mpeg2video', 'time_base': '1/90000'}]
    x = {'streams': vs, 'packets': [{'pts': i*3003, 'dts': i*3003 if i<4 else (i-4)*3003, 'duration': 3003, 'data_hash': str(i)} for i in range(12)]}
    y = copy.deepcopy(x)
    for i,p in enumerate(y['packets']):
        p['dts'] = i*3003
        p['pts'] = (i-1 if i>=5 else i)*3003
    return a,b,x,y


class BoundaryTests(unittest.TestCase):
    def test_detects_boundary_and_computes_gap(self):
        with patch.object(repair, 'probe', side_effect=fixtures()):
            result, _ = repair.plan('source','baseline')
        self.assertEqual(result['audio_packet'],4)
        self.assertEqual(result['video_packet'],5)
        self.assertEqual(result['silence_samples'],5442)

    def test_refuses_additional_audio_damage(self):
        values = fixtures(); values[0]['packets'][2]['pts'] += 100
        with patch.object(repair, 'probe', side_effect=values), self.assertRaisesRegex(ValueError,'additional'):
            repair.plan('source','baseline')

    def test_refuses_unmatched_video_reset(self):
        values=fixtures(); values[2]['packets'][4]['dts']=12012
        with patch.object(repair, 'probe', side_effect=values), self.assertRaisesRegex(ValueError,'duplicate picture'):
            repair.plan('source','baseline')

    def test_refuses_changed_video_payload(self):
        values=fixtures(); values[3]['packets'][8]['data_hash']='different'
        with patch.object(repair, 'probe', side_effect=values), self.assertRaisesRegex(ValueError,'video payloads'):
            repair.plan('source','baseline')

    def test_refuses_large_gap(self):
        values=fixtures()
        for p in values[1]['packets'][5:]: p['pts'] += 90000
        with patch.object(repair, 'probe', side_effect=values), self.assertRaises(ValueError):
            repair.plan('source','baseline')


if __name__ == '__main__': unittest.main()
