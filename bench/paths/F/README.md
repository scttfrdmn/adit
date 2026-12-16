# Path F: NIXL's OBJ (S3) plugin on the GPU host

**Not yet run.** Nothing here has produced a number. It is validated on a small fleet before use
(#137, step 8).

## What F measures

NIXL's own S3 plugin, as published in the `nixl-cu13` wheel (1.6.0, the release adit pins), runs
on the GPU host:
1. The S3 CRT engine fetches each object over the GPU host's ENA, using its CPU, into a pinned,
   NIXL-registered host buffer.
2. The buffer is copied to the GPU.
3. Every object is checked on the GPU against the manifest (law 2).

On AWS the OBJ engines take DRAM only. VRAM needs cuObject, which requires ConnectX hardware that
EC2 doesn't have. So, like B, F is bounded by the client's ENA and spends the host's CPU and memory
bandwidth. It is the closest NIXL-native alternative to adit (#121).

## Usage

```
PLAN=manifest.jsonl BUCKET=... REGION=us-east-1 bash bench/paths/F/run.sh <workload>
```

- **Contract:** the common contract is in `../README.md`.
- **Knobs:** listed at the top of `run.sh`: `throughput_target_gbps`, chunk size and objects in
  flight, swept to a plateau before measuring (law 3).
- **Manifest:** rows need `bucket` and `key`.
- **Credentials:** the backend signs requests with the instance role's credentials.
