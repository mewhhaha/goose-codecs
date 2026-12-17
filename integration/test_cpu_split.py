"""Reject corrupt or incomplete CPU attribution independently of DD access."""
import contextlib
import io
import tempfile
import unittest

from cpu_split import RECORD, Split


def stream(pid, finish=-1, match=40):
    return b"".join(RECORD.pack(255, pid, 10000, 100000, size, match*1000, 25000, 10000, 5000)
                    for size in [32768]*8+[finish])


class TraceTest(unittest.TestCase):
    def setUp(self):
        self.out = tempfile.TemporaryFile(buffering=0)
        self.addCleanup(self.out.close)
        self.split = Split(self.out)
        self.delta = {1: 240000, 2: 1200000, 3: 1300000, 4: 300000, 5: 500000}

    def batch(self, data, clients=1, mode="gzip"):
        self.out.write(data)
        self.split.record(mode, clients, 1, self.delta, True)

    def test_accounting(self):
        self.batch(b"opened\n", mode="identity")
        self.batch(stream(2)+b"closed\n"+stream(3), 2)
        with contextlib.redirect_stdout(io.StringIO()) as log:
            self.split.report("test")
        values = log.getvalue().splitlines()[-1].split()[-10:]
        self.assertEqual([round(float(v)*1000) for v in values],
                         [90, 900, 260, 400, 120, 360, 225, 90, 45, 180])

    def test_bad_record(self):
        for data in (b"?", stream(2)[:-1], stream(2)[:-RECORD.size], stream(2, 32768),
                     stream(1), stream(6), stream(2, match=-1), stream(2, match=95)):
            with self.subTest(data=data[-10:]), self.assertRaises(AssertionError):
                self.batch(data)
        with self.assertRaises(AssertionError):
            self.batch(stream(2), mode="identity")

    def test_inconsistent_clocks(self):
        self.delta[2] = 50
        self.batch(stream(2)+stream(3), 2)
        with self.assertRaises(AssertionError):
            self.split.report("test")

    def test_missing_owner(self):
        self.batch(stream(2))
        with self.assertRaises(AssertionError):
            self.split.report("test")


if __name__ == "__main__":
    if not __debug__:
        raise SystemExit("assertions required")
    unittest.main()
