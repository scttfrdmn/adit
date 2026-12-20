# SPDX-License-Identifier: Apache-2.0
"""R4's consumer step for every path (#24, #163): kmer.py's spectrum over a BAM a path has just
delivered into GPU memory, after the object's GPU SHA-256 oracle passed and outside the measured
window. Each object gets one JSON line in `out`, keyed by path and key; compare.py checks that every
path produced the same spectrum for every key.

Each key is consumed once per `out` file: a sweep delivers the same object many times, the oracle
checks every delivery, and the spectrum of identical bytes is identical, so later deliveries are
skipped. The BAI, when `bai_dir` has `<basename>.bai`, lets kmer.py walk records in parallel
segments; without it the walk is one thread per batch (correct, slow).

    from consume import Consumer
    c = Consumer(out, bai_dir, {"path": "B", "workload": "R4"})
    c(key, size, device, ptr, run)        # after the oracle passed for the bytes at ptr
"""
import json
import os
import sys
import time
import traceback

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))


class Consumer:
    def __init__(self, out, bai_dir=None, meta=None, k=21, bins_log2=24):
        self.out, self.bai_dir, self.meta, self.k, self.bits = out, bai_dir, dict(meta or {}), k, bins_log2
        self.spectra, self.done, self.failed = {}, set(), 0
        if os.path.exists(out):
            with open(out) as f:
                for line in f:
                    try:
                        r = json.loads(line)
                    except ValueError:
                        continue
                    if r.get("ok"):
                        self.done.add(r["key"])

    def bai(self, key):
        if not self.bai_dir:
            return None
        p = os.path.join(self.bai_dir, os.path.basename(key) + ".bai")
        return open(p, "rb").read() if os.path.exists(p) else None

    def __call__(self, key, size, device, ptr, run):
        """Spectrum of `size` bytes at device pointer `ptr`; returns the record written (or None if
        this key was already consumed into `out`)."""
        if key in self.done:
            return None
        rec = dict(self.meta, key=key, size=size, device=device, run=run, at=time.time())
        try:
            from kmer import Spectrum
            s = self.spectra.get(device)
            if s is None:
                s = self.spectra[device] = Spectrum(device, self.k, self.bits)
            bai = self.bai(key)
            rec.update(s.run(ptr, size, bai), ok=True)
            self.done.add(key)
        except Exception as e:  # the consumer's failure is recorded, not hidden; compare.py fails on it
            rec.update(ok=False, error=f"{type(e).__name__}: {e}", trace=traceback.format_exc(limit=3))
            self.failed += 1
        with open(self.out, "a") as f:
            f.write(json.dumps(rec, sort_keys=True) + "\n")
        return rec

    def note(self):
        """Short summary for a results row's notes."""
        return f"consume=kmer done={len(self.done)} failed={self.failed} out={os.path.basename(self.out)}"
