#!/usr/bin/env python3
"""Put the nightly signer's scripts pack in this run's own artifact store, by its digest (RFD 0265 row 4).

The run's own content-addressed store, admitted by this run's GitHub Actions OIDC token; no GitHub artifact.
nightly.yml's "Put the signer's scripts in this run's artifact store" step runs it from the job's checkout:

    python3 -I scripts/nightly/signer-scripts-put.py PACK SHA256

Refuses (exit 1, nothing put) a pack whose bytes are not SHA256, the digest its pack step recorded.
The fetch on the signer (no checkout) stays inline in nightly.yml and reads the bytes back by that digest.
"""
import hashlib, json, os, sys, time, urllib.error, urllib.request
route = os.environ.get("CMUX_CI_PUBLIC_URL") or "https://gh-events.cmux.com/github/ci"
def retry(f):
    for n in range(3):
        try:
            return f()
        except (urllib.error.URLError, OSError) as e:
            code = getattr(e, "code", None)
            if n == 2 or (code is not None and code not in (408, 429, 500, 502, 503, 504)):
                raise
            time.sleep(5 * (n + 1))
def call(body):
    u = os.environ["ACTIONS_ID_TOKEN_REQUEST_URL"]
    mint = urllib.request.Request(u + ("&" if "?" in u else "?") + "audience=cmux-fleet-client",
                                  headers={"Authorization": "bearer " + os.environ["ACTIONS_ID_TOKEN_REQUEST_TOKEN"]})
    tok = json.load(urllib.request.urlopen(mint, timeout=30))["value"]
    req = urllib.request.Request(route, data=json.dumps(body).encode(), method="POST",
                                 headers={"Authorization": "Bearer " + tok, "Content-Type": "application/json"})
    return json.load(urllib.request.urlopen(req, timeout=60))
path, want = sys.argv[1], sys.argv[2]
data = open(path, "rb").read()
if hashlib.sha256(data).hexdigest() != want:
    sys.exit(f"::error title=Signer scripts::{path} is not sha256 {want}, the digest its pack recorded; nothing put")
def put():
    a = call({"op": "put-url", "key": "sha256:" + want, "size": len(data)})
    req = urllib.request.Request(a["url"], data=data, method="PUT",
                                 headers={**(a.get("headers") or {}), "Content-Length": str(len(data))})
    urllib.request.urlopen(req, timeout=300).close()
retry(put)
print(f"signer scripts: put sha256:{want} ({len(data)} bytes) in this run's store")
