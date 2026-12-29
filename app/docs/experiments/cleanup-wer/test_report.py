import io
import unittest

from report import summarize


HEADER = "id,stage,words,edits,matchedITN,normalizedWords\n"


class ReportTests(unittest.TestCase):
    def test_corpus_rates_use_separate_denominators_in_any_order(self):
        rows = summarize(io.StringIO(HEADER + "1,5,9,1,2,7\n2,0,1,0,0,1\n"
                                     "2,5,1,1,1,1\n1,0,9,0,1,7\n"))
        self.assertEqual(rows, [(0, 2, 0, 10, "0.0000", 1, 8, "12.5000"),
                                (5, 2, 2, 10, "20.0000", 3, 8, "37.5000")])

    def test_legacy_counts_cannot_supply_normalized_rate(self):
        rows = summarize(io.StringIO("id,stage,words,edits,matchedITN\n1,5,2,3,1\n"))
        self.assertEqual(rows, [(5, 1, 3, 2, "150.0000", 1, "NA", "NA")])

    def test_reject_invalid_counts_or_unpaired_stages(self):
        valid = "1,0,2,0,1,2\n"
        for data in ("", valid * 2, valid + "2,1,2,0,1,2", valid + "1,1,2,0,1,3",
                     "1,0,2,0,1,0", "1,0,0,0,1,2", "1,0,2,0,1,", "1,0,2,-1,1,2",
                     "1,0,2,0,1", "1,0,2,0,1,2,3"):
            with self.subTest(data=data), self.assertRaises(ValueError):
                summarize(io.StringIO(HEADER + data))
