command -v bun >/dev/null || { echo "NO BUN"; exit 97; }; cd cloud-ts; bun install --frozen-lockfile 2>&1 | tail -1
timeout 1800 bun test > /tmp/zoe-f.$$ 2>&1; grep -E "^\(fail|^ *[0-9]+ (pass|fail)$" /tmp/zoe-f.$$ | sort -u | cut -c1-200; grep -qE "^ *[0-9]+ pass$" /tmp/zoe-f.$$ || { echo "NO RESULT"; exit 96; }; echo DONE25
