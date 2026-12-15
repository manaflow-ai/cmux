#!/usr/bin/env python3
# Prints the slowest units of a cargo --timings HTML: RUST-UNIT <phase> <name><target> start= dur= rmeta=
import json, re, sys
html = open(sys.argv[2]).read()
m = re.search(r"const UNIT_DATA = (\[.*?\]);\s", html, re.S)
if not m:
    sys.exit(0)
units = json.loads(m.group(1))
for u in sorted(units, key=lambda u: -u["duration"])[: int(sys.argv[3]) if len(sys.argv) > 3 else 12]:
    rmeta = u.get("rmeta_time")
    print("RUST-UNIT %s %s%s start=%.1f dur=%.1f rmeta=%s" % (sys.argv[1], u["name"], u.get("target", ""), u["start"], u["duration"], "-" if rmeta is None else "%.1f" % rmeta))
