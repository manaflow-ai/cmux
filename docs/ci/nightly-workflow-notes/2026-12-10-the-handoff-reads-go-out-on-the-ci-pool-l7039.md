# nightly.yml: the-handoff-reads-go-out-on-the-ci-pool

Moved from .github/workflows/nightly.yml to keep it under GitHub's workflow file size limit.

The handoff reads go out on the CI pool App tokens first (each its own hour) and github.token last: the
repository's one github.token bucket is every run's, and spent it compiled run 48218940652 on the signer.
A spent hour waits for its reset within the take's bound. scripts/ci/nightly_prebuild.py Tokens.
