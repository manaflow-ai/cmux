# nightly.yml: restore-only-no-save-nothing-restored-th

Moved from .github/workflows/nightly.yml to keep it under GitHub's workflow file size limit.

Restore only, no save: nothing restored the zig-packages entries this step saved (each was evicted
unread), and the warm Macs keep ~/.cache/zig themselves.
