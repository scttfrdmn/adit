#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Build an oracle manifest for objects that already exist in S3 (R1 staged weights, R4's public BAMs).

For each object it streams the bytes with `aws s3 cp <obj> -`, hashes 8 MiB parts and the whole
object, and writes one JSONL line in internal/manifest's format: hex part digests, hex whole
SHA-256, and S3's composite base64(sha256(d1 || ... || dn)) + "-n". When S3 stores a SHA-256
composite for the object (uploaded with --checksum-algorithm SHA256 at the same part size), the two
are compared: a mismatch fails the object (a neutral instrument, CLAUDE.md "Measurement"). Objects
without a stored checksum (public data from 2015) are marked `"reference": "download"`: path A's
download is their reference (design #1).

    python3 -I hack/manifest-s3.py --bucket B --keys keys.txt --region us-east-1 --out m.jsonl [--jobs 8]

Run it on a box in the bucket's region. Standard library only; needs the AWS CLI.
"""
import argparse
import base64
import hashlib
import json
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor


def stored_composite(bucket, key, region):
    out = subprocess.run(["aws", "s3api", "head-object", "--bucket", bucket, "--key", key, "--checksum-mode", "ENABLED",
                          "--region", region, "--output", "json"], capture_output=True, text=True)
    if out.returncode != 0:
        raise RuntimeError(f"head-object {key}: {out.stderr.strip()}")
    h = json.loads(out.stdout)
    return h["ContentLength"], h.get("ChecksumSHA256"), h.get("ChecksumType")


def manifest_line(bucket, key, region, part):
    size, stored, kind = stored_composite(bucket, key, region)
    p = subprocess.Popen(["aws", "s3", "cp", f"s3://{bucket}/{key}", "-", "--region", region, "--only-show-errors"],
                         stdout=subprocess.PIPE)
    whole, parts, n, buf = hashlib.sha256(), [], 0, bytearray()
    while True:
        b = p.stdout.read(1 << 20)
        if not b:
            break
        buf += b
        while len(buf) >= part:
            d = hashlib.sha256(bytes(buf[:part])).digest()
            parts.append(d); whole.update(buf[:part]); n += part
            del buf[:part]
    if buf:
        parts.append(hashlib.sha256(bytes(buf)).digest()); whole.update(buf); n += len(buf)
    if p.wait() != 0 or n != size:
        raise RuntimeError(f"{key}: read {n} of {size} bytes (aws s3 cp exit {p.returncode})")
    comp = base64.b64encode(hashlib.sha256(b"".join(parts)).digest()).decode() + f"-{len(parts)}"
    line = {"bucket": bucket, "key": key, "size": size, "sha256": whole.hexdigest(), "part_size": part,
            "parts": [d.hex() for d in parts], "composite": comp}
    if stored and kind == "COMPOSITE":
        if stored != comp:
            raise RuntimeError(f"{key}: our composite {comp} != S3's stored {stored} (part size differs, or the bytes do)")
        line["reference"] = "s3-checksum"
    else:
        line["reference"] = "download"
    return line


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bucket", required=True)
    ap.add_argument("--keys", required=True, help="file with one key per line")
    ap.add_argument("--region", default="us-east-1")
    ap.add_argument("--part-mib", type=int, default=8)
    ap.add_argument("--jobs", type=int, default=8)
    ap.add_argument("--out", required=True)
    a = ap.parse_args()
    keys = [k.strip() for k in open(a.keys) if k.strip()]
    with ThreadPoolExecutor(a.jobs) as ex, open(a.out, "w") as out:
        bad = 0
        for k, fut in [(k, ex.submit(manifest_line, a.bucket, k, a.region, a.part_mib << 20)) for k in keys]:
            try:
                line = fut.result()
                out.write(json.dumps(line) + "\n")
                print(f"ok {k} {line['size']} {line['composite']} reference={line['reference']}")
            except Exception as e:  # noqa: BLE001 - report every object, then fail
                bad += 1
                print(f"FAILED {k}: {e}", file=sys.stderr)
    sys.exit(1 if bad else 0)


if __name__ == "__main__":
    main()
