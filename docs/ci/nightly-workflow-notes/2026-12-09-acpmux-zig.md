# nightly.yml: acpmux-zig

Moved from .github/workflows/nightly.yml to keep it under GitHub's workflow file size limit.
Where: job `build-nightly-app`, before `export ZIG_KEEP_DIR="$HOME/Library/Caches/cmux-ci/zig"`.

ghostty-next's Zig for an in-tree acpmux build (app-build-in-tree-acpmux.sh), as refresh-compilation-cache,
from the install kept on this Mac (install-zig-ci.sh ZIG_KEEP_DIR).
