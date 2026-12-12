#!/usr/bin/env bash
# device-glyph-rebuild-ab.sh: what cmux#79956 (reland of #79620) saves. The DeviceGlyph SwiftPM build-tool plugin
# reruns gen-device-glyph-swift.py whenever webviews/src/ui/deviceGlyphKinds.json changes on disk; before the change
# the generator always rewrote DeviceGlyphKind.swift, so an edit that leaves the generated Swift the same (reformat,
# checkout, branch switch) still recompiled CmuxDeviceHub. One Mac, one checkout, one warm .build: each build rewrites
# the JSON with the same kinds at another indent (new bytes and mtime, same generated Swift) and times the incremental
# `swift build` with the generator as on this commit (after) and with its byte check removed (before), alternating arms.
#   cmux-ci run --class exclusive --measurement --os macos --script scripts/measure/device-glyph-rebuild-ab.sh --ref SHA [--arg rounds=4]
# Prints GLYPH-AB-ROW lines and GLYPH-AB {json} with the median seconds and compile jobs of each arm.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
rounds=4
for arg in "$@"; do case "$arg" in rounds=*) rounds="${arg#rounds=}" ;; *) echo "device-glyph-rebuild-ab: bad argument $arg" >&2; exit 2 ;; esac; done
exec python3 -I - "$rounds" <<'PY'
import json, os, re, statistics, subprocess, sys, time, platform
root = subprocess.check_output(["git", "rev-parse", "--show-toplevel"], text=True).strip()
os.chdir(root)
pkg = "Packages/Shared/CmuxDeviceHub"
src = "webviews/src/ui/deviceGlyphKinds.json"
gen = "scripts/cmux-next/gen-device-glyph-swift.py"
orig_gen = open(gen).read()
orig_src = open(src).read()
cond = "if not args.output.is_file() or args.output.read_bytes() != generated:"
assert cond in orig_gen, "generator has no byte check"
before_gen = orig_gen.replace(cond, "if True:")
kinds = json.loads(orig_src)
rounds = int(sys.argv[1]) if len(sys.argv) > 1 else 4
print(f"GLYPH-AB-MACHINE host={platform.node()} {platform.machine()} cpus={os.cpu_count()} "
      f"tree={subprocess.check_output(['git','rev-parse','HEAD^{tree}'],text=True).strip()}", flush=True)
subprocess.run(["swift", "--version"])

def build(tag):
    t0 = time.monotonic()
    p = subprocess.run(["swift", "build", "--package-path", pkg], capture_output=True, text=True)
    dt = time.monotonic() - t0
    out = p.stdout + p.stderr
    if p.returncode != 0:
        print(out[-4000:])
        raise SystemExit(f"build failed: {tag}")
    compiled = len(re.findall(r"Compiling CmuxDeviceHub ", out))
    gen_ran = "device-kind glyph" in out or "DeviceGlyphKind" in out
    return dt, compiled, gen_ran, out

rows = []
try:
    dt, c, g, _ = build("warm"); print(f"GLYPH-AB warm cold_build_s={dt:.2f}", flush=True)
    dt, c, g, _ = build("noop"); print(f"GLYPH-AB noop_build_s={dt:.2f} compiled={c}", flush=True)
    for i in range(rounds * 2):
        arm = "before" if i % 2 == 0 else "after"
        open(gen, "w").write(before_gen if arm == "before" else orig_gen)
        build("settle-gen")  # the generator script is a plugin input: settle its own rerun untimed
        indent = 1 if arm == "before" else 3  # differs from the last write each build, never the checked-in bytes
        open(src, "w").write(json.dumps(kinds, indent=indent) + "\n")
        dt, c, g, out = build(arm)
        rows.append((arm, dt, c))
        print(f"GLYPH-AB-ROW arm={arm} round={i // 2} seconds={dt:.2f} compiled_files={c} generator_ran={g}", flush=True)
        if i < 2:
            print("\n".join(l for l in out.splitlines() if l.startswith("["))[-3000:], flush=True)
finally:
    open(gen, "w").write(orig_gen)
    open(src, "w").write(orig_src)
med = {a: round(statistics.median([r[1] for r in rows if r[0] == a]), 2) for a in ("before", "after")}
cf = {a: statistics.median([r[2] for r in rows if r[0] == a]) for a in ("before", "after")}
print("GLYPH-AB " + json.dumps({"median_s": med, "median_compiled_files": cf,
      "saved_s": round(med["before"] - med["after"], 2), "rounds": rounds}), flush=True)
PY
