#!/usr/bin/env python3
"""decide "Validate pinned RC preparation": a prepare dispatch pins the exact RC branch commit and nothing else."""
import json, os, re
inputs = json.loads(os.environ["DISPATCH"])
sha = os.environ["GITHUB_SHA"]
if (os.environ["GITHUB_EVENT_NAME"] != "workflow_dispatch"
    or not re.fullmatch(r"refs/heads/rc/v[0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z.-]+)?", os.environ["GITHUB_REF"])
    or inputs.pop("rc_dry") != "prepare:" + sha):
    raise SystemExit("Expected prepare:<exact SHA of the selected RC version branch>")
if inputs.get("variants") not in ("arm64", "x86_64", "universal", "all"):
    raise SystemExit("Select arm64, x86_64, universal or all for RC preparation")
defaults = {"probe_mode": "off", "notary_test_import_part": "none", "cache_backend": "default"}
for name, value in inputs.items():
    if name not in ("force", "variants") and value not in (None, "", False, defaults.get(name)):
        raise SystemExit(f"RC preparation cannot be combined with {name}")
with open(os.environ["GITHUB_OUTPUT"], "a") as out:
    print(f"pin={sha}", file=out)
