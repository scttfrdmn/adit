# R4: genomics, large objects (1000 Genomes low-coverage mapped BAMs)

**Not yet run.** The workload was accepted on #24; BAM replaced CRAM on 2026-12-16.

- **Data:** 8 samples, one low-coverage mapped BAM each, read straight from `s3://1000genomes`
  (public, us-east-1): 15.6–44.4 GB per file, **190.4 GB** in all. The keys are in `keys.txt`. They
  are presigned like any other object; nothing is staged.
- **Oracle:** `hack/manifest-s3.py --bucket 1000genomes --keys bench/workloads/R4/keys.txt` builds
  the manifest. These objects have no stored S3 checksum, so the download is the reference (design
  #1).
- **GPU consumer and workload check** (`kmer.py`; the CPU reference, `kmer_ref.py`, is checked
  against a brute-force k-mer count and against the BAI on a real prefix; the GPU path has not run
  yet):
  1. split the BGZF blocks on the GPU;
  2. inflate them with nvCOMP's batched deflate;
  3. walk the BAM records and extract the 4-bit packed sequences;
  4. count canonical 21-mers.

  The histogram must be identical across paths, and identical to a pysam CPU reference
  (`kmer_ref.py`) on a slice.

## Validation (#137, step 8)

On a GPU box, with a prefix of a real BAM and its BAI:
- **Slice:** `kmer.py pre.bam --blocks 2000` must print the same `records`, `kmers` and
  `bins_sha256` as `kmer_ref.py pre.bam --blocks 2000`.
- **Full file:** with `--bai` (parallel segments) and without it (one walk per batch), the output
  must be identical.
