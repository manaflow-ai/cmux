#!/usr/bin/env bash
# Rerun the CI step "Validate the media publishing gate with real OCR" alone, timed, with Python stack dumps.
set -uo pipefail
t0=$(date +%s)
echo "probe: host $(uname -a | cut -c1-80); nproc $(nproc 2>/dev/null)"
if ! command -v tesseract >/dev/null && command -v apt-get >/dev/null; then
  s=$(date +%s); timeout 300 sudo -n apt-get -o DPkg::Lock::Timeout=120 update -qq; echo "probe: apt update rc=$? $(( $(date +%s)-s ))s"
  s=$(date +%s); timeout 300 sudo -n apt-get -o DPkg::Lock::Timeout=120 install -y -qq --no-install-recommends tesseract-ocr tesseract-ocr-eng >/dev/null; echo "probe: apt install rc=$? $(( $(date +%s)-s ))s"
fi
echo "probe: tesseract $(command -v tesseract) $(tesseract --version 2>&1 | head -1)"
s=$(date +%s)
timeout -s TERM 400 python3 -X faulthandler -c '
import faulthandler, signal, sys, runpy
faulthandler.register(signal.SIGTERM, all_threads=True)
faulthandler.dump_traceback_later(120, repeat=True)
sys.argv = ["tests/test_ci_pr_media_privacy.py", "-v", "SeededTermEndToEndTests"]
runpy.run_path(sys.argv[0], run_name="__main__")'
echo "probe: test rc=$? $(( $(date +%s)-s ))s; total $(( $(date +%s)-t0 ))s"
ps -eo pid,etime,args | grep -E "tesseract|swift|python" | grep -v grep | head
