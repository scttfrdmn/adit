# SPDX-License-Identifier: Apache-2.0
"""`--load-format adit`: each tensor-parallel rank fetches its checkpoint tensors from S3 into its
own GPU through adit, then hands them to vLLM's `model.load_weights` (R1, #137).

Layout is the Hugging Face safetensors repository as published, staged by hack/stage-model.sh.
Every vLLM layer takes full-shape checkpoint tensors and slices its rank's part itself, so:
- `slice=whole` (default): every rank fetches every tensor whole. That is correct for every layer,
  but it reads the checkpoint once per rank.
- `slice=rows`: for tensors whose rank slice is a contiguous range of rows (q/k/v/gate/up
  projections and their biases, the vocab embedding and lm_head: dim 0 split evenly over ranks),
  only the rank's rows are fetched into a full-shape tensor; the layer reads only those rows.
  Row-parallel tensors (o_proj, down_proj) and norms are still fetched whole. The checksum oracle
  (collective_rpc("compute_weight_checksums") against a reference load) guards this.

Tensors are fetched in waves into one registered staging buffer per rank (`staging_gib`), with
`inflight` ranges outstanding (adit.Client.get_many); each wave's tensors are views into the
buffer, yielded to load_weights, and synchronised before the next wave reuses it.

model_loader_extra_config keys: plan (JSONL with bucket, key, url per shard: aditctl presign),
proxies (list of http://ip:8480), slice (whole | rows), staging_gib (8), inflight (32),
backend (LIBFABRIC), chunk_mib (8). Anything else is an error.
"""
import json
import os
import re
import resource
import struct
import time
import urllib.request

import torch

from vllm.model_executor.model_loader.base_loader import BaseModelLoader

DTYPES = {"BF16": torch.bfloat16, "F16": torch.float16, "F32": torch.float32, "I64": torch.int64, "I32": torch.int32,
          "U8": torch.uint8, "BOOL": torch.bool}
SIZES = {"BF16": 2, "F16": 2, "F32": 4, "I64": 8, "I32": 4, "U8": 1, "BOOL": 1}
ROW_SPLIT = re.compile(r"(q_proj|k_proj|v_proj|gate_proj|up_proj)\.(weight|bias)$|embed_tokens\.weight$|lm_head\.weight$")


def header(url):
    """A safetensors shard's header, by HTTP range (metadata: it goes through host memory)."""
    def get(a, b):
        req = urllib.request.Request(url, headers={"Range": f"bytes={a}-{b}"})
        with urllib.request.urlopen(req, timeout=60) as r:
            return r.read()
    n = struct.unpack("<Q", get(0, 7))[0]
    return 8 + n, json.loads(get(8, 8 + n - 1))


class AditModelLoader(BaseModelLoader):
    def __init__(self, load_config):
        # vLLM builds the loader more than once per rank (init_device probes it): no I/O, no GPU here.
        super().__init__(load_config)
        x = dict(load_config.model_loader_extra_config or {})
        self.plan = x.pop("plan")
        self.proxies = x.pop("proxies")
        self.slice = x.pop("slice", "whole")
        self.staging = int(float(x.pop("staging_gib", 8)) * (1 << 30))
        self.inflight = int(x.pop("inflight", 32))
        self.backend = x.pop("backend", "LIBFABRIC")
        self.chunk = int(x.pop("chunk_mib", 8)) << 20
        if x:
            raise ValueError(f"adit loader: unexpected model_loader_extra_config keys {sorted(x)}")
        if self.slice not in ("whole", "rows"):
            raise ValueError("adit loader: slice must be whole or rows")
        self.stats = {}

    def download_model(self, model_config):
        pass  # nothing is downloaded: the bytes go S3 -> proxies -> this rank's GPU

    def _tensors(self, rank, tp):
        """(name, shard_path, url, abs_start, abs_end, dtype, shape, fetch ranges) per tensor."""
        shards = [json.loads(l) for l in open(self.plan) if l.strip()]
        out = []
        for s in shards:
            if not s["key"].endswith(".safetensors"):
                continue
            base, hdr = header(s["url"])
            path = f"{s['bucket']}/{s['key']}"
            for name, t in hdr.items():
                if name == "__metadata__":
                    continue
                a, b = t["data_offsets"]
                start, end, shape, dt = base + a, base + b, t["shape"], t["dtype"]
                ranges = [(start, end, 0)]
                if self.slice == "rows" and ROW_SPLIT.search(name) and shape and shape[0] % tp == 0:
                    row = (end - start) // shape[0]
                    r0, r1 = rank * shape[0] // tp, (rank + 1) * shape[0] // tp
                    ranges = [(start + r0 * row, start + r1 * row, r0 * row)]
                out.append((name, path, s["url"], start, end, dt, shape, ranges))
        return out

    def _iter(self, model_config):
        import adit
        from vllm.distributed import get_tensor_model_parallel_rank, get_tensor_model_parallel_world_size

        rank, tp = get_tensor_model_parallel_rank(), get_tensor_model_parallel_world_size()
        dev = torch.cuda.current_device()
        tensors = self._tensors(rank, tp)
        staging = torch.empty(self.staging, dtype=torch.uint8, device=f"cuda:{dev}")
        client = adit.Client(f"r1-rank{rank}-{os.getpid()}", self.proxies, staging.data_ptr(), staging.numel(),
                             device=dev, chunk=self.chunk, backend=self.backend)
        fetched = reqs_n = s3 = 0
        i = 0
        while i < len(tensors):
            # Pack one wave of full-shape tensors into the staging buffer.
            wave, off = [], 0
            while i < len(tensors):
                n = tensors[i][4] - tensors[i][3]
                if n > self.staging:
                    raise RuntimeError(f"{tensors[i][0]}: {n} bytes > staging_gib")
                if wave and off + n > self.staging:
                    break
                wave.append((tensors[i], off))
                off += (n + 255) // 256 * 256
                i += 1
            torch.cuda.synchronize()  # the previous wave's copies into parameters are done
            reqs = [(t[1], t[2], a, b, o + rel) for t, o in wave for (a, b, rel) in t[7]]
            got = client.get_many(reqs, self.inflight)
            fetched += sum(g[0] for g in got)
            s3 += sum(g[1] for g in got)
            reqs_n += len(reqs)
            for (name, _, _, a, b, dt, shape, _), o in wave:
                yield name, staging[o:o + (b - a)].view(DTYPES[dt]).view(shape)
        torch.cuda.synchronize()
        self.stats = {"rank": rank, "tp": tp, "tensors": len(tensors), "requests": reqs_n, "bytes_fetched": fetched,
                      "s3_requests": s3, "slice": self.slice}
        del client, staging

    def load_weights(self, model, model_config):
        # adit.Client refuses to construct on a NIXL stub build (ClientAgent::new), so no stub ever
        # produces a number here.
        r0, t0 = resource.getrusage(resource.RUSAGE_SELF), time.monotonic()
        loaded = model.load_weights(self._iter(model_config))
        wall = time.monotonic() - t0
        r1 = resource.getrusage(resource.RUSAGE_SELF)
        self.stats.update({"load_s": round(wall, 3), "cpu_s": round((r1.ru_utime - r0.ru_utime) + (r1.ru_stime - r0.ru_stime), 3),
                           "params_loaded": len(loaded) if loaded is not None else None})
        print("adit-loader " + json.dumps(self.stats), flush=True)
