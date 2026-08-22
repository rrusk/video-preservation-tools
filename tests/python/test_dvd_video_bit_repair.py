from pathlib import Path
import sys
import tempfile
import unittest
sys.path.insert(0, str(Path(__file__).resolve().parents[2]/'dvd_preservation'))
from dvd_video_bit_repair import locate_bit


def pes(payload):
    return b'\0\0\1\xe0'+(len(payload)+3).to_bytes(2,'big')+b'\x80\0\0'+payload


class VideoBitRepairTests(unittest.TestCase):
    def check_location(self, data, context, offset):
        with tempfile.TemporaryDirectory() as directory:
            path=Path(directory)/'source.mpg';path.write_bytes(data)
            recipe={'context_hex':context.hex(),'context_offset':offset}
            location=locate_bit(path,recipe)
            self.assertEqual(data[location],context[offset])
            return location

    def test_context_inside_packet(self):
        self.assertEqual(self.check_location(pes(b'abcdefghijk'),b'cdefg',2),13)

    def test_context_crosses_pes_header(self):
        data=pes(b'abcdefgh')+pes(b'ijklmnop')
        self.assertEqual(self.check_location(data,b'efghijkl',4),26)

    def test_target_before_crossed_header(self):
        data=pes(b'abcdefgh')+pes(b'ijklmnop')
        self.assertEqual(self.check_location(data,b'efghijkl',2),15)

    def test_ambiguous_context_refused(self):
        with self.assertRaisesRegex(ValueError,'found 2'):
            self.check_location(pes(b'abcdef')+pes(b'abcdef'),b'abcde',2)

    def test_missing_context_refused(self):
        with self.assertRaisesRegex(ValueError,'found 0'):
            self.check_location(pes(b'abcdef'),b'xxxxx',2)


if __name__=='__main__': unittest.main()
