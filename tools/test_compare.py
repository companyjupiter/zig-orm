from pathlib import Path
import tempfile
import unittest
from compare import compare


class PairedTests(unittest.TestCase):
    def test_validate_and_compare(self):
        with tempfile.TemporaryDirectory() as directory:
            files = [Path(directory) / str(i) for i in range(4)]
            pairs = [files[:2], files[2:]]
            for path, tail in zip(files, [4000, 1000, 1000, 2000]):
                path.write_text(f"workers=4 ops=20 ops/s=30 errors=0 p50/p95/p99 ns=3/4/{tail}\n"
                                "max_ns=9999 rejected=0 failures=0 reconnects=0\n")
            self.assertIn("faster=1/2", compare(pairs))
            self.assertIn("median_paired_saving_ms=0.0010", compare(pairs))
            with self.assertRaises(ValueError):
                compare([pairs[0], pairs[0]])
            valid = files[0].read_text()
            for bad in [valid * 2, valid.replace("workers=4", "workers=16"),
                        valid.replace("errors=0", "errors=1"), valid.replace("ops=20", "ops=21"),
                        valid.replace("reconnects=0", "reconnects=2"), ""]:
                files[0].write_text(bad)
                with self.assertRaises(ValueError):
                    compare(pairs)


if __name__ == "__main__":
    unittest.main()
