# nightly.yml: self-hosted-macos-runners-reuse-the-work

Moved from .github/workflows/nightly.yml to keep it under GitHub's workflow file size limit.

Self-hosted macOS runners reuse the workspace. A job cancelled or
killed mid-checkout can leave a stale .git/modules/*/index.lock that
fails every later submodule checkout (e.g. ghostty). Clear them first.
