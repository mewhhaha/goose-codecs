"""Validate accounting without running or simulating a benchmark."""
import tempfile
import unittest

from queue_profile import Queue, FRAME


class TestQueue(unittest.TestCase):
    def setUp(self):
        self.file = tempfile.TemporaryFile(buffering=0)
        self.addCleanup(self.file.close)
        self.trace = Queue(self.file)

    def stream(self, **changes):
        values = dict(seq=144,step=0,size=0,wire=22,delay=10)
        values.update(changes)
        return b"opened\n"+b"".join(
            FRAME.pack(253,16*i,0,32768,32792,10,20,30) for i in range(1,9)
        )+FRAME.pack(253,*values.values(),20,30)+b"closed\n"

    def record(self,data,mode="gzip"):
        self.file.write(data)
        self.trace.record(mode,1,True,[100,3,0,0])

    def test_stream(self):
        self.record(self.stream(seq=144))
        self.assertEqual(len(self.trace.frames["gzip",1]),9)
        with self.assertRaises(AssertionError):
            self.record(self.stream(seq=144))

    def test_invalid(self):
        for changes in [dict(seq=128),dict(step=1),dict(size=1),dict(wire=23),dict(delay=-1)]:
            with self.subTest(changes=changes), self.assertRaises(AssertionError):
                self.trace.last = [0]*16
                self.record(self.stream(**changes))
        with self.assertRaises(AssertionError):
            self.record(b"\xfd")
        with self.assertRaises(AssertionError):
            self.trace.last = [0]*16
            self.record(self.stream(seq=144),"identity")


if __name__ == "__main__":
    if not __debug__:
        raise SystemExit("assertions required")
    unittest.main()
