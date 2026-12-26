#!/usr/bin/env bash
# Throwaway: a cargo in front of the real one that also writes cargo's list of the units a build uses.
set -euo pipefail
d="$RUNNER_TEMP/zz-shim"
mkdir -p "$d"
real="$(command -v cargo)"
printf '#!/usr/bin/env bash\nexec python3 -I %q cargo %q "$@"\n' "$GITHUB_WORKSPACE/zz-proof/zz-proof.py" "$real" >"$d/cargo"
chmod +x "$d/cargo"
echo "$d" >>"$GITHUB_PATH"
echo "cargo is $real"
