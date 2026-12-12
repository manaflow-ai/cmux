# nightly.yml: find "$GITHUB_WORKSPACE" -maxdepth 4 -type d -path '*/scripts/ci' -not -path '*/node_modules/*' -pru

A skipped mirror checkout has no scripts to replace yet; its fallback checkout has its own overlay step.
