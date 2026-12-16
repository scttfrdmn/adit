# R1: model weight load into vLLM

**Not yet run.** R1a is Qwen2.5-72B-Instruct (145 GB, 37 safetensors shards) at TP=8 on one
p5en.48xlarge. R1b is Mixtral-8x22B. Both were accepted on #24.

## Pieces
- **Staging:** `hack/stage-model.sh` puts the Hugging Face repository at a pinned commit in the
  bench bucket, with S3-stored SHA-256 composites, plus a manifest.
- **`adit_vllm/`:** the vLLM general plugin (entry point `vllm.general_plugins`) that adds
  `--load-format adit`. Each rank fetches its tensors through `adit.Client.get_many` into a
  registered staging buffer, in waves, and hands them to `model.load_weights`.
  - `slice=whole`: every rank reads every tensor.
  - `slice=rows`: a rank reads only its rows of column-split tensors.

  Install it into the client venv with `pip install bench/workloads/R1/adit_vllm`.
- **`run.py`:** one path per process. It measures `LLM(...)` construction to the first token with
  host-wide counters, and checks every rank's weight checksums against a reference load.
  `--check logprobs` is the separate batch-invariant run that compares greedy logprobs.

## Comparators
Each runs at its best configuration (law 3):

| Path | How it loads |
|---|---|
| B | `runai_streamer` with `distributed=true`, `concurrency` swept |
| A, D | the best of `instanttensor` (NVMe; CUFILE on FSx, the only in-tree GDS path at TP=8) and `safetensors` |
| C | `safetensors` from the mount |

Path A is also charged its S3 → NVMe staging time and cost.

## Open (for Scott)
- **Do pre-sharded layouts count for headline numbers?** They are `sharded_state` and
  `runai_streamer_sharded`; adit could read them too. The recommendation is the published HF
  layout for the headline, with pre-sharded as a second row for every path.
- **Row-parallel tensors amplify reads.** o_proj and down_proj are 49.5 GB at Qwen-72B and are
  strided per rank. With byte-range fetches, each rank reads them whole, which is 3.4× the ideal
  bytes. A strided 2-D fetch in adit would remove that; it would be a G4 lever.
