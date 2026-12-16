#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""CPU reference for R4's GPU consumer (kmer.py): the same hashed canonical k-mer spectrum, computed
with the Python standard library and numpy from a BAM's first `--blocks` BGZF blocks.

Definition (shared with kmer.py; any change must be made in both):
- **Records counted:** every alignment record whose first byte lies in the first `--blocks` BGZF
  blocks' decompressed bytes. Records with flag & 0x900 (secondary, supplementary) are skipped.
- **K-mers:** every k-mer of k = 21 bases in SEQ that contains only A, C, G or T (any other code
  resets the window). The k-mer is 2-bit encoded (A=0, C=1, G=2, T=3, first base most significant),
  and the canonical value is min(forward, reverse complement).
- **Bin:** splitmix64's finalizer of the canonical value, top `--bins-log2` bits (default 24).
- **Output:** the bins as little-endian uint32, their SHA-256, and the totals (records counted,
  bases, k-mers).

    python3 -I bench/workloads/R4/kmer_ref.py <file.bam> [--blocks 2000] [--bins-log2 24] [--k 21]

`file.bam` may be a prefix of a BAM, provided it holds the first `--blocks` blocks plus enough of the
next ones for the last counted record to end (the script says so if not).
"""
import argparse
import hashlib
import json
import struct
import sys
import zlib

import numpy as np

M1, M2, M3 = np.uint64(0x9E3779B97F4A7C15), np.uint64(0xBF58476D1CE4E5B9), np.uint64(0x94D049BB133111EB)
CODE = np.full(16, 255, dtype=np.uint8)  # BAM 4-bit code -> 2-bit base (255 = not ACGT)
CODE[1], CODE[2], CODE[4], CODE[8] = 0, 1, 2, 3


def bgzf_blocks(data, want):
    """Yield (offset, block_len, isize, decompressed) for up to `want` blocks, plus lookahead."""
    off, n = 0, 0
    while off + 18 <= len(data) and n < want:
        if data[off:off + 4] != b"\x1f\x8b\x08\x04" or data[off + 12:off + 14] != b"BC":
            raise SystemExit(f"bad BGZF header at {off}")
        blen = struct.unpack_from("<H", data, off + 16)[0] + 1
        if off + blen > len(data):
            break
        isize = struct.unpack_from("<I", data, off + blen - 4)[0]
        raw = zlib.decompress(bytes(data[off + 18:off + blen - 8]), -15)
        if len(raw) != isize:
            raise SystemExit(f"block at {off}: inflated {len(raw)} != isize {isize}")
        yield off, blen, isize, raw
        off += blen
        n += 1


def splitmix_bins(vals, bits):
    z = vals + M1
    z = (z ^ (z >> np.uint64(30))) * M2
    z = (z ^ (z >> np.uint64(27))) * M3
    z = z ^ (z >> np.uint64(31))
    return (z >> np.uint64(64 - bits)).astype(np.int64)


def kmers(seq2, k):
    """Canonical k-mer values (uint64) of one read's 2-bit codes (255 = break)."""
    good = seq2 != 255
    out = []
    i, n = 0, len(seq2)
    while i < n:
        if not good[i]:
            i += 1
            continue
        j = i
        while j < n and good[j]:
            j += 1
        run = seq2[i:j].astype(np.uint64)
        if len(run) >= k:
            w = len(run) - k + 1
            fwd = np.zeros(w, dtype=np.uint64)
            rev = np.zeros(w, dtype=np.uint64)
            for t in range(k):
                fwd = (fwd << np.uint64(2)) | run[t:t + w]
                rev = rev | ((np.uint64(3) - run[t:t + w]) << np.uint64(2 * t))
            out.append(np.minimum(fwd, rev))
        i = j
    return np.concatenate(out) if out else np.zeros(0, dtype=np.uint64)


def spectrum(data, blocks, bits=24, k=21):
    stream, ustarts = bytearray(), []
    for _, _, isize, raw in bgzf_blocks(data, blocks + 64):
        ustarts.append(len(stream))
        stream += raw
    if len(ustarts) < blocks:
        blocks = len(ustarts)
    limit = ustarts[blocks] if blocks < len(ustarts) else len(stream)
    if stream[:4] != b"BAM\x01":
        raise SystemExit("not a BAM (magic)")
    l_text = struct.unpack_from("<i", stream, 4)[0]
    p = 8 + l_text
    n_ref = struct.unpack_from("<i", stream, p)[0]
    p += 4
    for _ in range(n_ref):
        l_name = struct.unpack_from("<i", stream, p)[0]
        p += 4 + l_name + 4
    bins = np.zeros(1 << bits, dtype=np.uint32)
    reads = bases = nk = 0
    batch = []
    while p < limit:
        if p + 4 > len(stream):
            raise SystemExit("prefix too short for the last counted record: pass more bytes")
        bsz = struct.unpack_from("<i", stream, p)[0]
        if p + 4 + bsz > len(stream):
            raise SystemExit("prefix too short for the last counted record: pass more bytes")
        l_read_name = stream[p + 12]
        n_cigar = struct.unpack_from("<H", stream, p + 16)[0]
        flag = struct.unpack_from("<H", stream, p + 18)[0]
        l_seq = struct.unpack_from("<i", stream, p + 20)[0]
        if not flag & 0x900 and l_seq > 0:
            s = p + 36 + l_read_name + 4 * n_cigar
            packed = np.frombuffer(bytes(stream[s:s + (l_seq + 1) // 2]), dtype=np.uint8)
            codes = np.empty(2 * len(packed), dtype=np.uint8)
            codes[0::2], codes[1::2] = packed >> 4, packed & 15
            v = kmers(CODE[codes[:l_seq]], k)
            reads += 1
            bases += l_seq
            nk += len(v)
            batch.append(v)
            if len(batch) >= 4096:
                np.add.at(bins, splitmix_bins(np.concatenate(batch), bits), 1)
                batch = []
        p += 4 + bsz
    if batch:
        np.add.at(bins, splitmix_bins(np.concatenate(batch), bits), 1)
    return bins, {"blocks": blocks, "records": reads, "bases": bases, "kmers": nk, "k": k, "bins_log2": bits,
                  "end_upos": p, "bins_sha256": hashlib.sha256(bins.astype("<u4").tobytes()).hexdigest()}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("bam")
    ap.add_argument("--blocks", type=int, default=2000)
    ap.add_argument("--bins-log2", type=int, default=24)
    ap.add_argument("--k", type=int, default=21)
    a = ap.parse_args()
    with open(a.bam, "rb") as f:
        data = f.read()
    _, stats = spectrum(memoryview(data), a.blocks, a.bins_log2, a.k)
    print(json.dumps(stats))


if __name__ == "__main__":
    sys.exit(main())
