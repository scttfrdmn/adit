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

## Workload check across paths (#163)

Every path's delivered bytes go through the same spectrum, still on the GPU that received them,
after their SHA-256 oracle passed and outside the measured window. Each key is consumed once per
results file (the spectrum of identical bytes is identical; the oracle checks every delivery).

- **Paths B, C, D, F:** `CONSUME=kmer BAI_DIR=<dir> bash bench/paths/<P>/run.sh R4` passes
  `--consume kmer` to `gpuload.py`. The spectra go to `${OUT%.csv}.consume.jsonl`, and the row's
  notes say how many objects were consumed and how many failed.
- **Path E:** adit-get measures throughput. `adit_consume.py --plan plan.jsonl --proxies ... --devices
  0,...,7 --out bench/runs/E-R4.consume.jsonl --bai-dir <dir>` delivers each BAM through adit-py's
  `Client` over the same proxies, checks the oracle, then runs the spectrum.
- **Check:** `python3 bench/workloads/R4/compare.py bench/runs/*R4*.consume.jsonl` prints one line
  per key. It exits 1 if any two spectra of a key disagree, if any consumer record failed, or if
  a path is missing a key another path consumed.
- **BAIs** (8.7 MB for HG00096) make the record walk parallel. Fetch them once, outside any
  window:
  `mkdir -p $BAI_DIR; while read -r k; do aws s3 cp --quiet --no-sign-request "s3://1000genomes/$k.bai" "$BAI_DIR/"; done <bench/workloads/R4/keys.txt`
  (for a cross-region copy of the data, use that bucket instead).
