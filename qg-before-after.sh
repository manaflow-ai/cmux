set -o pipefail
mkdir -p /tmp/before/tests && cp qg-before-loop.py /tmp/before/loop.py
python3 - <<'PY'
p="/tmp/before/loop.py"; s=open(p).read()
s=s.replace("def main() -> int:\n    ap = argparse.ArgumentParser(","def build_parser():\n    ap = argparse.ArgumentParser(",1)
s=s.replace("    args = ap.parse_args()\n","    return ap\n\n\ndef main() -> int:\n    args = build_parser().parse_args()\n",1)
open(p,"w").write(s)
PY
cp scripts/cmux-next/tests/test_loop_clean_push.py scripts/cmux-next/tests/test_loop_shim.py /tmp/before/tests/
echo "== before: clean push"; python3 /tmp/before/tests/test_loop_clean_push.py 2>&1 | tail -25
echo "== before: loop_shim"; python3 /tmp/before/tests/test_loop_shim.py 2>&1 | tail -25
echo "== after: loop_shim"; python3 -m unittest scripts/cmux-next/tests/test_loop_shim.py 2>&1 | tail -25
echo "== after: control_settings"; python3 -m unittest scripts/cmux-next/tests/test_control_settings.py 2>&1 | tail -25
exit 0
