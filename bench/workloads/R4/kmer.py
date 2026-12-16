#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""R4's GPU consumer: a hashed canonical k-mer spectrum of a BAM that is already in GPU memory.

The definition is kmer_ref.py's (the CPU reference), and the two must agree bin for bin. On the GPU:
1. A single-thread kernel indexes the BGZF blocks: offset, length, inflated size, header checks.
2. Blocks are inflated in batches by nvCOMP's batched deflate (the low-level C API through
   ctypes, from the nvidia-libnvcomp wheel) into 64 KiB slots, then compacted into one contiguous
   stream per batch, plus a few lookahead blocks so that the batch's last record can end.
3. Records are walked in parallel. One thread walks each segment between known record starts: the
   first record (after the BAM header), the BAI's linear-index virtual offsets, and the record
   carried over from the previous batch. Each thread must end exactly on the next start, or the
   run fails. Without a BAI, one thread walks each batch: it is correct but slow, for slices.
4. For every record not flagged 0x900, each 21-mer of A/C/G/T is 2-bit encoded, made canonical,
   hashed with splitmix64's finalizer, and counted into 2^bins_log2 uint32 bins.

The bytes never leave the GPU. The host reads back only the block count, the batch carry and
errors, the totals, and the bins (64 MiB) to hash them.

    python3 bench/workloads/R4/kmer.py <file.bam> [--bai file.bai] [--blocks N] [--device 0]
        (loads a local file into the GPU, for validation against kmer_ref.py)
    from kmer import Spectrum; Spectrum(device).run(ptr, size, bai_bytes)   (from a path's loader)
"""
import argparse
import ctypes
import hashlib
import json
import os
import struct
import sys
import time

import cupy as cp

SRC = r"""
typedef unsigned long long u64; typedef unsigned int u32; typedef unsigned char u8;
__device__ __forceinline__ u32 ld16(const u8* p) { return (u32)p[0] | ((u32)p[1] << 8); }
__device__ __forceinline__ u32 ld32(const u8* p) {
    return (u32)p[0] | ((u32)p[1] << 8) | ((u32)p[2] << 16) | ((u32)p[3] << 24); }
__device__ __forceinline__ u64 mix(u64 x) {
    x += 0x9E3779B97F4A7C15ull; x = (x ^ (x >> 30)) * 0xBF58476D1CE4E5B9ull;
    x = (x ^ (x >> 27)) * 0x94D049BB133111EBull; return x ^ (x >> 31); }

// out: [0] blocks, [1] error code, [2] error offset
extern "C" __global__ void bgzf_index(const u8* d, u64 size, u64 cap, u64* cstart, u32* blen, u32* isize, u64* out) {
    if (threadIdx.x | blockIdx.x) return;
    u64 off = 0, n = 0;
    while (off + 28 <= size) {
        const u8* p = d + off;
        if (p[0] != 0x1f || p[1] != 0x8b || p[2] != 8 || p[3] != 4 || ld16(p + 10) != 6 || p[12] != 'B' ||
            p[13] != 'C' || ld16(p + 14) != 2) { out[1] = 1; out[2] = off; break; }
        u32 bl = ld16(p + 16) + 1;
        if (off + bl > size) { out[1] = 2; out[2] = off; break; }
        if (n >= cap) { out[1] = 3; out[2] = off; break; }
        cstart[n] = off; blen[n] = bl; isize[n] = ld32(p + bl - 4); n++; off += bl;
    }
    if (!out[1] && off != size) { out[1] = 4; out[2] = off; }
    out[0] = n;
}

// One CUDA block per chunk: dst[doff[c] .. +len[c]) = src[soff[c] .. +len[c]).
extern "C" __global__ void gather(const u8* src, const u64* soff, const u32* len, u8* dst, const u64* doff) {
    u64 c = blockIdx.x; const u8* s = src + soff[c]; u8* t = dst + doff[c];
    for (u32 i = threadIdx.x; i < len[c]; i += blockDim.x) t[i] = s[i];
}

// out[0]: offset of the first alignment record in the stream; all-ones = not a BAM, -2 = truncated.
extern "C" __global__ void bam_header(const u8* s, u64 n, u64* out) {
    if (threadIdx.x | blockIdx.x) return;
    if (n < 12 || s[0] != 'B' || s[1] != 'A' || s[2] != 'M' || s[3] != 1) { out[0] = ~0ull; return; }
    u64 p = 8 + (u64)ld32(s + 4);
    if (p + 4 > n) { out[0] = ~0ull - 1; return; }
    u32 nref = ld32(s + p); p += 4;
    for (u32 i = 0; i < nref; i++) {
        if (p + 4 > n) { out[0] = ~0ull - 1; return; }
        p += 4 + (u64)ld32(s + p) + 4;
    }
    out[0] = p;
}

// res: [0] where the open last segment stopped (the next batch's first record), [1] error, [2] where.
extern "C" __global__ void spectrum(const u8* s, u64 slen, const u64* starts, const u64* ends, int nseg,
                                    int last_open, int k, int bits, u32* bins, u64* tot, u64* res) {
    int i = blockIdx.x * blockDim.x + threadIdx.x;
    if (i >= nseg) return;
    u64 p = starts[i], e = ends[i];
    u64 mask = (k >= 32) ? ~0ull : ((1ull << (2 * k)) - 1);
    u64 reads = 0, bases = 0, km = 0;
    while (p < e) {
        if (p + 36 > slen) { res[1] = 1; res[2] = p; return; }
        u64 q = p + 4 + (u64)ld32(s + p);
        if (q > slen) { res[1] = 1; res[2] = p; return; }
        u32 lrn = s[p + 12], ncig = ld16(s + p + 16), flag = ld16(s + p + 18);
        int lseq = (int)ld32(s + p + 20);
        if (!(flag & 0x900) && lseq > 0) {
            const u8* sq = s + p + 36 + lrn + 4ull * ncig;
            u64 f = 0, r = 0; int run = 0;
            for (int j = 0; j < lseq; j++) {
                u32 c = (j & 1) ? (sq[j >> 1] & 15) : (sq[j >> 1] >> 4);
                int b = c == 1 ? 0 : c == 2 ? 1 : c == 4 ? 2 : c == 8 ? 3 : -1;
                if (b < 0) { run = 0; f = 0; r = 0; continue; }
                f = ((f << 2) | (u64)b) & mask;
                r = (r >> 2) | ((u64)(3 - b) << (2 * (k - 1)));
                if (++run >= k) { u64 cv = f < r ? f : r; atomicAdd(&bins[mix(cv) >> (64 - bits)], 1u); km++; }
            }
            reads++; bases += (u64)lseq;
        }
        p = q;
    }
    if (i == nseg - 1 && last_open) res[0] = p;
    else if (p != e) { res[1] = 2; res[2] = p; }
    atomicAdd(&tot[0], reads); atomicAdd(&tot[1], bases); atomicAdd(&tot[2], km);
}
"""

SLOT = 1 << 16  # BGZF inflates to at most 64 KiB per block


class _Opts(ctypes.Structure):
    _fields_ = [("backend", ctypes.c_int), ("sort_before_hw_decompress", ctypes.c_int), ("reserved", ctypes.c_char * 56)]


class _Align(ctypes.Structure):
    _fields_ = [("input", ctypes.c_size_t), ("output", ctypes.c_size_t), ("temp", ctypes.c_size_t)]


class Nvcomp:
    """nvCOMP's low-level batched deflate, through ctypes."""

    def __init__(self):
        lib = os.environ.get("NVCOMP_LIB")
        if not lib:
            import nvidia.libnvcomp as m  # the nvidia-libnvcomp-cu13 wheel
            lib = os.path.join(os.path.dirname(m.__file__), "lib64", "libnvcomp.so.6")
        self.lib = ctypes.CDLL(lib)
        self.opts = _Opts(0, 0, b"\0" * 56)
        al = _Align()
        self.lib.nvcompBatchedDeflateDecompressGetRequiredAlignments.argtypes = [_Opts, ctypes.POINTER(_Align)]
        st = self.lib.nvcompBatchedDeflateDecompressGetRequiredAlignments(self.opts, ctypes.byref(al))
        if st != 0:
            raise RuntimeError(f"nvcomp alignments: status {st}")
        self.align = (al.input, al.output, al.temp)
        self.lib.nvcompBatchedDeflateDecompressGetTempSize.argtypes = [
            ctypes.c_size_t, ctypes.c_size_t, _Opts, ctypes.POINTER(ctypes.c_size_t), ctypes.c_size_t]
        self.lib.nvcompBatchedDeflateDecompressAsync.argtypes = [
            ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p, ctypes.c_size_t,
            ctypes.c_void_p, ctypes.c_size_t, ctypes.c_void_p, _Opts, ctypes.c_void_p, ctypes.c_void_p]

    def temp_bytes(self, n, total):
        t = ctypes.c_size_t(0)
        st = self.lib.nvcompBatchedDeflateDecompressGetTempSize(n, SLOT, self.opts, ctypes.byref(t), total)
        if st != 0:
            raise RuntimeError(f"nvcomp temp size: status {st}")
        return t.value

    def decompress(self, comp_ptrs, comp_bytes, out_bytes, actual, n, temp, out_ptrs, statuses, stream):
        st = self.lib.nvcompBatchedDeflateDecompressAsync(
            comp_ptrs.data.ptr, comp_bytes.data.ptr, out_bytes.data.ptr, actual.data.ptr, n,
            temp.data.ptr, temp.nbytes, out_ptrs.data.ptr, self.opts, statuses.data.ptr, stream.ptr)
        if st != 0:
            raise RuntimeError(f"nvcomp decompress: status {st}")


def bai_voffsets(bai):
    """Every non-zero linear-index virtual offset in a BAI (each is a record start), sorted."""
    if bai[:4] != b"BAI\x01":
        raise ValueError("not a BAI")
    p, out = 4, set()
    n_ref = struct.unpack_from("<i", bai, p)[0]
    p += 4
    for _ in range(n_ref):
        n_bin = struct.unpack_from("<i", bai, p)[0]
        p += 4
        for _ in range(n_bin):
            _, n_chunk = struct.unpack_from("<Ii", bai, p)
            p += 8 + 16 * n_chunk
        n_intv = struct.unpack_from("<i", bai, p)[0]
        p += 4
        out.update(v for v in struct.unpack_from(f"<{n_intv}Q", bai, p) if v)
        p += 8 * n_intv
    return sorted(out)


class Spectrum:
    def __init__(self, device=0, k=21, bins_log2=24, batch_blocks=16384, lookahead=16):
        self.dev, self.k, self.bits, self.B, self.L = device, k, bins_log2, batch_blocks, lookahead
        with cp.cuda.Device(device):
            self.mod = cp.RawModule(code=SRC, options=("-std=c++14",))
            self.fn = {n: self.mod.get_function(n) for n in ("bgzf_index", "gather", "bam_header", "spectrum")}
        self.nv = Nvcomp()

    def run(self, ptr, size, bai=None, max_blocks=None, partial=False):
        """Spectrum of the BAM at device pointer `ptr` (`size` bytes). Returns a stats dict.

        partial=True accepts a truncated final block (a prefix of a BAM, for slice validation)."""
        t0 = time.monotonic()
        with cp.cuda.Device(self.dev):
            stream = cp.cuda.get_current_stream()
            d = cp.ndarray((size,), cp.uint8, memptr=cp.cuda.MemoryPointer(cp.cuda.UnownedMemory(ptr, size, self, self.dev), 0))
            dp = ctypes.c_uint64(ptr).value
            cap = size // 4096 + 65536
            cstart = cp.zeros(cap, cp.uint64); blen = cp.zeros(cap, cp.uint32); isize = cp.zeros(cap, cp.uint32)
            out = cp.zeros(3, cp.uint64)
            self.fn["bgzf_index"]((1,), (1,), (d, cp.uint64(size), cp.uint64(cap), cstart, blen, isize, out))
            n, err, at = (int(x) for x in out.get())
            if err in (2, 4) and partial:
                err = 0
            if err:
                raise RuntimeError(f"BGZF index: error {err} at offset {at} (1 header, 2 truncated, 3 cap, 4 trailing bytes)")
            cstart, blen, isize = cstart[:n], blen[:n], isize[:n]
            ustart = cp.concatenate([cp.zeros(1, cp.uint64), cp.cumsum(isize.astype(cp.uint64))])
            counted = n if max_blocks is None else min(n, max_blocks)
            bai_up = None
            if bai:
                vo = cp.asarray(bai_voffsets(bai), dtype=cp.uint64)
                co, uo = vo >> cp.uint64(16), vo & cp.uint64(0xFFFF)
                idx = cp.searchsorted(cstart, co)
                ok = (idx < n) & (cstart[cp.minimum(idx, n - 1)] == co)
                if not bool(ok.all()):
                    raise RuntimeError("BAI offsets do not land on BGZF block starts")
                bai_up = cp.unique(ustart[idx] + uo)
            bins = cp.zeros(1 << self.bits, cp.uint32)
            tot = cp.zeros(3, cp.uint64)
            carry, segs = None, 0
            for b0 in range(0, counted, self.B):
                b1 = min(b0 + self.B, counted)
                be = min(b1 + self.L, n)
                m = be - b0
                U0, U1, UE = (int(x) for x in ustart[[b0, b1, be]].get())
                # Inflate [b0, be) into 64 KiB slots, then compact into one stream.
                cb = (blen[b0:be] - 26).astype(cp.uint64)
                src = cstart[b0:be] + cp.uint64(18)
                a_in = self.nv.align[0]
                if a_in > 1:
                    padded = (cb + cp.uint64(a_in - 1)) // cp.uint64(a_in) * cp.uint64(a_in)
                    soff = cp.concatenate([cp.zeros(1, cp.uint64), cp.cumsum(padded)[:-1]])
                    stage = cp.empty(int(padded.sum()) + a_in, cp.uint8)
                    self.fn["gather"]((m,), (256,), (d, src, cb.astype(cp.uint32), stage, soff))
                    comp_ptrs = cp.uint64(stage.data.ptr) + soff
                else:
                    comp_ptrs = cp.uint64(dp) + src
                slots = cp.empty(m * SLOT, cp.uint8)
                out_ptrs = cp.uint64(slots.data.ptr) + cp.arange(m, dtype=cp.uint64) * cp.uint64(SLOT)
                out_bytes = cp.full(m, SLOT, cp.uint64)
                actual = cp.zeros(m, cp.uint64)
                status = cp.zeros(m, cp.int32)
                temp = cp.empty(max(1, self.nv.temp_bytes(m, m * SLOT)), cp.uint8)
                self.nv.decompress(comp_ptrs, cb, out_bytes, actual, m, temp, out_ptrs, status, stream)
                if int(cp.count_nonzero(status)) or not bool((actual == isize[b0:be].astype(cp.uint64)).all()):
                    raise RuntimeError(f"nvcomp: {int(cp.count_nonzero(status))} failed blocks in [{b0}, {be})")
                sl = cp.empty(UE - U0, cp.uint8)
                self.fn["gather"]((m,), (256,), (slots, cp.arange(m, dtype=cp.uint64) * cp.uint64(SLOT),
                                                 isize[b0:be], sl, ustart[b0:be] - cp.uint64(U0)))
                del slots, temp
                # Record starts in [U0, U1): the first record (header, batch 0) or the carry, then BAI starts.
                if carry is None:
                    h = cp.zeros(1, cp.uint64)
                    self.fn["bam_header"]((1,), (1,), (sl, cp.uint64(UE - U0), h))
                    first = int(h.get()[0])
                    if first >= (1 << 63):
                        raise RuntimeError("not a BAM, or its header does not fit the first batch")
                    carry = U0 + first
                if carry >= U1:
                    continue
                st = cp.asarray([carry], dtype=cp.uint64)
                if bai_up is not None:
                    inb = bai_up[(bai_up > cp.uint64(carry)) & (bai_up < cp.uint64(U1))]
                    st = cp.concatenate([st, inb])
                ends = cp.concatenate([st[1:], cp.asarray([U1], dtype=cp.uint64)])
                ns = int(st.size)
                res = cp.zeros(3, cp.uint64)
                self.fn["spectrum"](((ns + 127) // 128,), (128,),
                                    (sl, cp.uint64(UE - U0), st - cp.uint64(U0), ends - cp.uint64(U0), cp.int32(ns),
                                     cp.int32(1), cp.int32(self.k), cp.int32(self.bits), bins, tot, res))
                r = [int(x) for x in res.get()]
                if r[1]:
                    raise RuntimeError(f"record walk: error {r[1]} at stream offset {U0 + r[2]} "
                                       "(1 = record runs past the lookahead, 2 = segment did not end on the next start)")
                carry, segs = U0 + r[0], segs + ns
            stream.synchronize()
            secs = time.monotonic() - t0
            reads, bases, km = (int(x) for x in tot.get())
            hb = hashlib.sha256(bins.get().astype("<u4").tobytes()).hexdigest()
        return {"blocks": counted, "blocks_total": n, "records": reads, "bases": bases, "kmers": km, "k": self.k,
                "bins_log2": self.bits, "end_upos": carry, "segments": segs, "bai": bai is not None,
                "bins_sha256": hb, "secs": round(secs, 3)}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("bam")
    ap.add_argument("--bai")
    ap.add_argument("--blocks", type=int, help="count only records starting in the first N blocks (a slice)")
    ap.add_argument("--device", type=int, default=0)
    ap.add_argument("--bins-log2", type=int, default=24)
    ap.add_argument("--k", type=int, default=21)
    a = ap.parse_args()
    data = open(a.bam, "rb").read()
    with cp.cuda.Device(a.device):
        buf = cp.asarray(bytearray(data), dtype=cp.uint8)
    bai = open(a.bai, "rb").read() if a.bai else None
    s = Spectrum(a.device, a.k, a.bins_log2).run(buf.data.ptr, buf.nbytes, bai, a.blocks, partial=True)
    print(json.dumps(s))


if __name__ == "__main__":
    sys.exit(main())
