#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""R4's workload check across paths (#24, #163): every path must produce the same k-mer spectrum
for every BAM it delivered. Reads the consumer's JSON lines (consume.py, one file or more per path)
and compares records, bases, kmers and bins_sha256 per key across every ok record, from every path.

Fails (exit 1) when, for any key:
- two ok records disagree (any path, any delivery);
- a consumer record failed (ok=false), even if another delivery of that key succeeded;
- a path that consumed some keys is missing one that another path consumed (--allow-missing to
  only warn).

    python3 bench/workloads/R4/compare.py bench/runs/*.consume.jsonl [--allow-missing]
"""
import argparse
import collections
import json
import sys

FIELDS = ("records", "bases", "kmers", "k", "bins_log2", "bins_sha256")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("files", nargs="+")
    ap.add_argument("--allow-missing", action="store_true")
    a = ap.parse_args()
    ok = collections.defaultdict(lambda: collections.defaultdict(set))  # key -> path -> {tuple}
    failed = collections.defaultdict(list)  # (key, path) -> errors
    paths = set()
    for fn in a.files:
        with open(fn) as f:
            for n, line in enumerate(f, 1):
                if not line.strip():
                    continue
                r = json.loads(line)
                p, k = r.get("path", "?"), r["key"]
                paths.add(p)
                if r.get("ok"):
                    ok[k][p].add(tuple(r.get(x) for x in FIELDS))
                else:
                    failed[(k, p)].append(f"{fn}:{n}: {r.get('error')}")
    bad = 0
    keys = sorted(set(ok) | {k for k, _ in failed})
    print("key,paths,agree,records,kmers,bins_sha256")
    for k in keys:
        vals = set().union(*ok[k].values()) if ok[k] else set()
        agree = len(vals) == 1
        have = sorted(ok[k])
        missing = sorted(paths - set(have))
        if len(vals) > 1:
            bad += 1
            for p in have:
                for v in sorted(ok[k][p], key=str):
                    print(f"  DISAGREE {k} {p}: " + " ".join(f"{f}={x}" for f, x in zip(FIELDS, v)), file=sys.stderr)
        if missing:
            print(f"  MISSING {k}: no ok spectrum from {' '.join(missing)}", file=sys.stderr)
            bad += 0 if a.allow_missing else 1
        v = next(iter(vals)) if agree else (None,) * len(FIELDS)
        print(f"{k},{' '.join(have)},{'yes' if agree else ('NO' if vals else 'none')},{v[0]},{v[2]},{v[5]}")
    for (k, p), errs in sorted(failed.items()):
        bad += 1
        for e in errs:
            print(f"  FAILED {k} {p}: {e}", file=sys.stderr)
    print(f"# {len(keys)} keys, paths {' '.join(sorted(paths))}: {'PASS' if bad == 0 else f'FAIL ({bad})'}",
          file=sys.stderr)
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
