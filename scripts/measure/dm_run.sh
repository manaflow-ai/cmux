set -uo pipefail
T="${RUNNER_TEMP:-/tmp}"; export T; ulimit -n 65536 || true; free -g | sed -n 2p
python3 - "$T/shipped" 5c6407da879afa95e938837b316496268a277dfe <<'P' || exit 1
import hashlib, json, os, sys, urllib.request
into, sha = sys.argv[1:3]; base = f"https://files.cmux.com/cmux-tui/{sha}/"
get = lambda name: urllib.request.urlopen(urllib.request.Request(base + name, headers={"User-Agent": "memory-item-nightly/1"}), timeout=120).read()
sums = json.loads(get("manifest.json"))["binaries"]; os.makedirs(into)
for name, local in {"cmux-tui": "cmux-tui", "cmux-tui-host": "cmux-tui-host"}.items():
    name += "-x86_64-unknown-linux-musl"; body = get(name); assert hashlib.sha256(body).hexdigest() == sums[name], name
    open(f"{into}/{local}", "wb").write(body); os.chmod(f"{into}/{local}", 0o755)
P
g() { local n="$1" b="$2"; shift 2; for r in 1 2 3; do echo "DM $n r$r $(python3 scripts/measure/daemon-memory.py "$b/cmux-tui" "$@" 2>&1 | tail -3 | tr '\n' ' ')"; done; }
for b in "$T/shipped" "$T"/arms/*; do [ -f "$b/cmux-tui" ] || continue; chmod +x "$b"/*; a=$(basename $b)
 g $a-both "$b"; g $a-tabs "$b" --switches 0; g $a-switch "$b" --terminals 0; done
