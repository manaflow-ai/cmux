set -o pipefail
T=scripts/cmux-next/tests/test_loop_clean_push.py
echo "== after (this branch)"; python3 -m unittest $T 2>&1 | tail -4; after=$?
mkdir -p /tmp/before/tests && cp qg-before-loop.py /tmp/before/loop.py
python3 - <<'PY'
p="/tmp/before/loop.py"; s=open(p).read()
s=s.replace("def main() -> int:\n    ap = argparse.ArgumentParser(","def build_parser():\n    ap = argparse.ArgumentParser(",1)
s=s.replace("    args = ap.parse_args()\n","    return ap\n\n\ndef main() -> int:\n    args = build_parser().parse_args()\n",1)
open(p,"w").write(s)
PY
cp $T /tmp/before/tests/
echo "== before (base loop.py, parser only extracted)"; python3 -m unittest /tmp/before/tests/test_loop_clean_push.py 2>&1 | grep -E "needs a clean|FAIL|Ran|OK|AssertionError" | head -8
echo "== the script suite"; python3 -I scripts/cmux-next/tests/run-script-tests.py 2>&1 | tail -5
exit $after
