set +e
cd cmux-tui
nproc; free -g | head -2
S=$(date +%s); cargo bench --no-run -p cmux-chat-markdown -p cmux-palette-ranker -p cmux-launch-record -p cmux-api-compat > /tmp/b.log 2>&1; echo "BUILD4_S $(( $(date +%s)-S )) rc=$?"; tail -3 /tmp/b.log
S=$(date +%s); cargo bench --no-run -p acpmux --bench stderr_clean --bench log_volume > /tmp/b2.log 2>&1; echo "BUILD_ACPMUX_S $(( $(date +%s)-S )) rc=$?"; tail -3 /tmp/b2.log
for pb in cmux-chat-markdown:parse cmux-palette-ranker:rank cmux-launch-record:read cmux-api-compat:rex_parity cmux-api-compat:version_pin acpmux:stderr_clean acpmux:log_volume; do
  p=${pb%%:*}; b=${pb#*:}
  S=$(date +%s%N); timeout 300 cargo bench -q -p $p --bench $b > /tmp/o.txt 2>/tmp/e.txt; rc=$?; E=$(( ($(date +%s%N)-S)/1000000 ))
  echo "=== $pb ms=$E rc=$rc"; cat /tmp/o.txt | tail -20; tail -3 /tmp/e.txt
done
echo "TARGET_DIR $(cargo metadata --format-version 1 --no-deps 2>/dev/null | python3 -c 'import json,sys;print(json.load(sys.stdin)["target_directory"])')"
