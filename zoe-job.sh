T=scripts/cmux-next/tests/reload-parallel-prep-and-store-sync.test.sh
echo "== with"; bash $T; echo "exit $?"
echo "== without"; git show HEAD:scripts/reload.sh > /dev/null 2>&1; python3 - <<'P'
p='scripts/reload.sh'; s=open(p).read(); s=s.replace(' --output "$own" 2>/dev/null)',' 2>/dev/null)').replace('"$script" --output "$own" >"$out_log"','"$script" >"$out_log"').replace("printf '%s' \"$own\" > \"$out_bin\"","printf '%s' \"$(\"$script\" --cached-only --print-path)\" > \"$out_bin\""); open(p,'w').write(s)
P
python3 - <<'P'
p='scripts/cmux-next/tests/reload-parallel-prep-and-store-sync.test.sh'; s=open(p).read()
i=s.index('own="$(cd "$repo"'); j=s.index('[[ -z "$(ls -A "$TMP/prep-tmp1")" ]]'); open(p,'w').write(s[:i]+s[j:])
P
bash $T; echo "exit $?"; command -v shellcheck && shellcheck -S warning scripts/reload.sh $T | head -20; echo DONERL
