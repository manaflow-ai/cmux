cd cloud-ts && bun install --frozen-lockfile >/dev/null 2>&1; bunx tsc --noEmit -p . > /tmp/tsc.$$; r=$?; sed "s/^/TSC /" /tmp/tsc.$$; echo "TSC exit $r"; exit 0
