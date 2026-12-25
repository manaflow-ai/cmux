"""On a guest: one request to the hub with this machine's own credential. Prints the status, the code and safe fields only."""
import json, os, sys, urllib.request, urllib.error
hub, method, path = sys.argv[1:4]; body = sys.argv[4] if len(sys.argv) > 4 else None
c = json.load(open(os.path.expanduser("~/.acpmux/machine-credential.json")))
if path == "self": print(json.dumps({"machine_id": c.get("machine_id") or c.get("machineId"), "keys": sorted(c)})); sys.exit()
q = urllib.request.Request(hub + path, data=body.encode() if body else None, method=method, headers={"authorization": "Bearer " + c["credential"], "content-type": "application/json", "user-agent": "cmux-pair-e2e"})
try:
    with urllib.request.urlopen(q, timeout=30) as r: s, raw = r.status, r.read()
except urllib.error.HTTPError as e: s, raw = e.code, e.read()
try: a = json.loads(raw)
except ValueError: a = {}
out = {"status": s, "code": a.get("code"), "has": sorted(a)}
if isinstance(a.get("daemons"), list): out["daemons"] = [{k: d.get(k) for k in ("daemonId", "host", "name")} for d in a["daemons"]]
if "peer_name" in a: out["peer_name"] = a["peer_name"]
if isinstance(a.get("peers"), list): out["peers"] = len(a["peers"])
print(json.dumps(out))
