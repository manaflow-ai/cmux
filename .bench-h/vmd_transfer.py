#!/usr/bin/env python3
"""cmux-vmd transfer bench: how long a build output takes to come back, and whether a file written right after
create survives.

Leo, 2026-11-29: "you decouple the agent's machine from the machine they work with stuff on so it can't softlock
itself". The offloaded build in docs/findings/2026-11-29-sandbox-same-harness-bench.md spent ~1.2 s of its 18 s
moving a 4.9 MB binary back through exec base64 chunks. This bench times the ways a caller can get bytes out:

  exec_b64   one exec of `base64 -w0 FILE`, decoded here (what the bench did, in one call)
  file_get   GET /v1/machines/{id}/files?path=FILE (raw HTTP; over vsock it is base64 in JSON unless the daemon
             runs with --raw-guest-io, then raw bytes)
  file_put   PUT /v1/machines/{id}/files?path=FILE with the same bytes

and one race check per machine:

  tmp_survives  right after create returns, PUT /tmp/cmux-vmd-first-write, then wait for
                `systemctl is-system-running --wait` and read it back. A guest that answers before systemd mounts
                tmpfs on /tmp loses the file under the mount.

Run it once against a daemon without --raw-guest-io and once with it, same host, same image, same n: that is the
before and after. Writes JSON (schema vmd-transfer/v1) to --out and a markdown table to stdout. Deletes only the
machines it made.

  python3 tools/cloud-bench/vmd_transfer.py --url http://127.0.0.1:7070 --token-file /etc/cmux-vmd/token \\
      --n 20 --size-mb 5 --label raw --out vmd-transfer-raw.json
"""
from __future__ import annotations

import argparse
import base64
import datetime as dt
import hashlib
import json
import socket
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

SCHEMA = "vmd-transfer/v1"
OPS = ("create", "exec_b64", "file_get", "file_put")
FIRST = "/tmp/cmux-vmd-first-write"
BIG = "/root/cmux-vmd-transfer.bin"


class ApiError(Exception):
    def __init__(self, status: int, body: str):
        super().__init__(f"HTTP {status}: {body[:300]}")
        self.status = status


class Vmd:
    def __init__(self, base: str, token: str, timeout: float = 120.0):
        self.base = base.rstrip("/")
        self._token = token
        self.timeout = timeout

    def raw(self, method: str, path: str, data: bytes | None = None, ctype: str = "application/json") -> bytes:
        req = urllib.request.Request(self.base + path, data=data, method=method,
                                     headers={"authorization": f"Bearer {self._token}", "content-type": ctype})
        try:
            with urllib.request.urlopen(req, timeout=self.timeout) as r:
                return r.read()
        except urllib.error.HTTPError as e:
            raise ApiError(e.code, e.read().decode("utf-8", "replace")) from None

    def call(self, method: str, path: str, body: dict | None = None) -> dict:
        out = self.raw(method, path, json.dumps(body).encode() if body is not None else None)
        return json.loads(out) if out else {}

    def sh(self, mid: str, command: str, timeout_ms: int = 60000) -> tuple[int, bytes, bytes]:
        r = self.call("POST", f"/v1/machines/{mid}/exec",
                      {"program": "/bin/sh", "args": ["-c", command], "timeout_ms": timeout_ms})
        dec = lambda k: base64.b64decode(r.get(k) or "")  # noqa: E731
        return r.get("exit_code", -1), dec("stdout"), dec("stderr")

    def files(self, mid: str, path: str) -> str:
        return f"/v1/machines/{mid}/files?path={urllib.parse.quote(path, safe='')}"


def pct(xs: list[float], q: float) -> float | None:
    if not xs:
        return None
    s = sorted(xs)
    k = (len(s) - 1) * q
    lo = int(k)
    hi = min(lo + 1, len(s) - 1)
    return round(s[lo] + (s[hi] - s[lo]) * (k - lo), 2)


def summarize(samples: dict[str, list[float]]) -> dict:
    return {op: {"p50": pct(xs, 0.5), "p90": pct(xs, 0.9), "max": round(max(xs), 2) if xs else None, "n": len(xs)}
            for op, xs in samples.items()}


def ms(t: float) -> float:
    return (time.perf_counter() - t) * 1000.0


def iteration(vmd: Vmd, args, samples: dict, survived: list, errors: list, made: list) -> None:
    body = {"vcpus": args.vcpus, "mem_mib": args.mem_mib}
    if args.image:
        body["image"] = args.image
    t = time.perf_counter()
    reply = vmd.call("POST", "/v1/machines", body)
    mid = (reply.get("machine") or reply)["id"]
    made.append(mid)
    samples["create"].append(ms(t))
    # The race: the first guest call, straight after create returns, writes into /tmp.
    marker = f"first-write {mid}".encode()
    vmd.raw("PUT", vmd.files(mid, FIRST), marker, "application/octet-stream")
    vmd.sh(mid, "timeout 60 systemctl is-system-running --wait >/dev/null 2>&1; true", 70000)
    try:
        got = vmd.raw("GET", vmd.files(mid, FIRST))
    except ApiError as e:
        got = f"<{e}>".encode()
    survived.append(got == marker)

    size = args.size_mb * 1000 * 1000
    code, _, err = vmd.sh(mid, f"head -c {size} /dev/urandom > {BIG} && sha256sum {BIG}", 120000)
    if code != 0:
        raise RuntimeError(f"make {BIG}: exit {code}: {err[:200]!r}")
    want = vmd.sh(mid, f"sha256sum {BIG}")[1].split()[0].decode()

    t = time.perf_counter()
    code, out, _ = vmd.sh(mid, f"base64 -w0 {BIG}", 120000)
    data = base64.b64decode(out)
    samples["exec_b64"].append(ms(t))
    if hashlib.sha256(data).hexdigest() != want:
        errors.append(f"{mid}: exec_b64 bytes differ")

    t = time.perf_counter()
    data = vmd.raw("GET", vmd.files(mid, BIG))
    samples["file_get"].append(ms(t))
    if hashlib.sha256(data).hexdigest() != want:
        errors.append(f"{mid}: file_get bytes differ")

    t = time.perf_counter()
    vmd.raw("PUT", vmd.files(mid, BIG + ".back"), data, "application/octet-stream")
    samples["file_put"].append(ms(t))
    back = vmd.sh(mid, f"sha256sum {BIG}.back")[1].split()[0].decode()
    if back != want:
        errors.append(f"{mid}: file_put bytes differ")


def table(doc: dict) -> str:
    rows = [f"### {doc['label']} ({doc['size_mb']} MB, n={doc['n']}, {doc['host']})", "",
            "| Op | n | p50 ms | p90 ms | max ms |", "|---|---:|---:|---:|---:|"]
    for op in OPS:
        s = doc["summary"][op]
        rows.append(f"| {op} | {s['n']} | {s['p50']} | {s['p90']} | {s['max']} |")
    rows.append(f"| tmp_survives | {doc['tmp_survives']} | | | |")
    return "\n".join(rows)


def main(argv=None) -> int:
    p = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    p.add_argument("--url", default="http://127.0.0.1:7070")
    p.add_argument("--token-file", default="/etc/cmux-vmd/token")
    p.add_argument("--n", type=int, default=20)
    p.add_argument("--size-mb", type=int, default=5)
    p.add_argument("--vcpus", type=int, default=2)
    p.add_argument("--mem-mib", type=int, default=4096)
    p.add_argument("--image", default=None)
    p.add_argument("--label", default="run", help="e.g. base64 or raw: names the arm in the output")
    p.add_argument("--host", default=socket.gethostname())
    p.add_argument("--out", default=None)
    a = p.parse_args(argv)
    with open(a.token_file) as f:
        vmd = Vmd(a.url, f.read().strip())
    samples: dict[str, list[float]] = {op: [] for op in OPS}
    survived: list[bool] = []
    errors: list[str] = []
    for i in range(a.n):
        made: list[str] = []
        try:
            iteration(vmd, a, samples, survived, errors, made)
        except (ApiError, OSError, RuntimeError, KeyError) as e:
            errors.append(f"iteration {i}: {e}")
        except KeyboardInterrupt:
            for mid in made:
                try:
                    vmd.call("DELETE", f"/v1/machines/{mid}")
                except (ApiError, OSError):
                    pass
            return 130
        for mid in made:
            try:
                vmd.call("DELETE", f"/v1/machines/{mid}")
            except (ApiError, OSError) as e:
                errors.append(f"delete {mid}: {e}")
    doc = {"schema": SCHEMA, "label": a.label, "host": a.host, "size_mb": a.size_mb, "n": a.n,
           "vcpus": a.vcpus, "mem_mib": a.mem_mib, "image": a.image,
           "at": dt.datetime.now(dt.timezone.utc).isoformat(timespec="seconds"),
           "summary": summarize(samples), "samples": samples,
           "tmp_survives": f"{sum(survived)}/{len(survived)}", "errors": errors}
    if a.out:
        with open(a.out, "w") as f:
            json.dump(doc, f, indent=2)
    print(table(doc))
    for e in errors:
        print(f"error: {e}", file=sys.stderr)
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
