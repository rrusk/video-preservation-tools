from fractions import Fraction
from pathlib import Path
import sys
import unittest
sys.path.insert(0, str(Path(__file__).resolve().parents[2]/'dvd_preservation'))
from dvd_extraction_scope import prefix_limit


class ScopeTests(unittest.TestCase):
    def test_later_reset_can_be_excluded(self):
        self.assertEqual(prefix_limit([{'dts':x} for x in (0,1,10,0,1)], Fraction(1),7), (8.0,10.0))

    def test_reset_inside_guard_requires_full_repair(self):
        self.assertIsNone(prefix_limit([{'dts':x} for x in (0,1,8,0,1)], Fraction(1),7))

    def test_no_reset_leaves_full_extraction(self):
        self.assertIsNone(prefix_limit([{'dts':x} for x in range(15)], Fraction(1),7))

    def test_first_reset_controls_decision(self):
        self.assertIsNone(prefix_limit([{'dts':x} for x in (0,2,0,20,0)], Fraction(1),7))

    def test_start_offset_is_accounted_for(self):
        self.assertIsNone(prefix_limit([{'dts':x} for x in (100,110,0)], Fraction(1),9))

    def test_invalid_bound_is_refused(self):
        for value in (0,-1,float('nan'),float('inf')):
            with self.assertRaises(ValueError): prefix_limit([{'dts':0}],Fraction(1),value)


if __name__ == '__main__': unittest.main()
