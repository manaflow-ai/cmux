# nightly.yml: the-verified-patched-zig-install-itself

Moved from .github/workflows/nightly.yml to keep it under GitHub's workflow file size limit.

The verified, patched Zig install itself, at its version-pinned path: a warm Mac reuses it with no
download or extraction (install-zig-ci.sh ZIG_KEEP_DIR; 2.6 min cold in run 45562645699).
