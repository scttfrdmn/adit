# R4: genomics, large objects (1000 Genomes low-coverage mapped BAMs)

**Not yet run.** The workload was accepted on #24; BAM replaced CRAM on 2026-12-16.

- **Data:** 8 samples, one low-coverage mapped BAM each, read straight from `s3://1000genomes`
  (public, us-east-1): 15.6–44.4 GB per file, **190.4 GB** in all. The keys are in `keys.txt`. They
  are presigned like any other object; nothing is staged.
- **Oracle:** `hack/manifest-s3.py --bucket 1000genomes --keys bench/workloads/R4/keys.txt` builds
  the manifest. These objects have no stored S3 checksum, so the download is the reference (design
  #1).
- **GPU consumer and workload check** (`kmer.py`, still to be written):
  1. split the BGZF blocks on the GPU;
  2. inflate them with nvCOMP's batched deflate;
  3. walk the BAM records and extract the 4-bit packed sequences;
  4. count canonical 21-mers.

  The histogram must be identical across paths, and identical to a pysam CPU reference
  (`kmer_ref.py`) on a slice.
