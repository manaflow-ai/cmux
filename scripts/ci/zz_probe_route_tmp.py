import sys, importlib.util
from pathlib import Path
ROOT=Path(".").resolve()
spec=importlib.util.spec_from_file_location("r", ROOT/"scripts/ci/fast_tier_cargo_route.py"); r=importlib.util.module_from_spec(spec); spec.loader.exec_module(r)
for args,labels in ((["webviews/src/app.tsx","docs/x.md"],{"full-ci"}),(["cmux-next-ios/App/CmuxMobileApp.swift","docs/x.md"],{"full-ci"}),(["scripts/cmux-next/tests/fast-tier.test.sh"],set())):
    print(args, r.reaches(args, labels, ROOT))
sys.path.insert(0,"tests"); sys.path.insert(0,"scripts/ci")
import test_cmux_next_route as t
reads=t.native_script_reads()
for k in ("scripts/cmux-next/build-acpmux.sh","scripts/ci/tailnet-go.sh","scripts/ci/acpmux-build-features.sh"):
    print(k, reads.get(k))
two=[(p,rs) for p,rs in reads.items() if any(r2 in reads for r2 in rs) and p.startswith("scripts/")][:8]
print("two-deep:",two)
