from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch
sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'dvd_preservation'))
from dvd_staged_output import staged_output
import dvd_best_effort_trim as fallback


class PublicationTests(unittest.TestCase):
    def test_failed_validation_preserves_existing_files(self):
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory) / 'output.mpg'
            report = Path(directory) / 'report.json'
            output.write_bytes(b'original'); report.write_text('original report')
            with self.assertRaises(ValueError):
                with staged_output(output, report) as (candidate, candidate_report):
                    candidate.write_bytes(b'bad candidate')
                    candidate_report.write_text('bad report')
                    raise ValueError('validation failed')
            self.assertEqual(output.read_bytes(), b'original')
            self.assertEqual(report.read_text(), 'original report')
            self.assertEqual(len(list(Path(directory).iterdir())), 2)

    def test_success_publishes_pair(self):
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory) / 'output.mpg'; report = Path(directory) / 'report.json'
            with staged_output(output, report) as (candidate, candidate_report):
                candidate.write_bytes(b'validated'); candidate_report.write_text('report')
            self.assertEqual(output.read_bytes(), b'validated')
            self.assertEqual(report.read_text(), 'report')

    def test_partial_fallback_returns_failure_and_maps_subtitles(self):
        with tempfile.TemporaryDirectory() as directory:
            source = Path(directory) / 'input.mpg'; source.write_bytes(b'source')
            def run(command, **kwargs):
                if '-c' in command:
                    self.assertIn('0:s?', command)
                    Path(command[-1]).write_bytes(b'partial')
                    return type('Result', (), {'returncode': 1})()
                return type('Result', (), {'returncode': 0})()
            with patch.object(sys, 'argv', ['fallback', str(source), '--start', '0', '--end', '1']), patch.object(fallback.subprocess, 'run', side_effect=run):
                self.assertEqual(fallback.main(), 1)


if __name__ == '__main__':
    unittest.main()
