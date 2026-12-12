# nightly.yml: shelf-checkout

Moved from .github/workflows/nightly.yml to keep it under GitHub's workflow file size limit.
Where: job `check-nightly-app-store-shelf`, before `- *ci-infra-scripts`.

Why: nightly 47451759537 (2026-12-05): this job's checkout died on a loaded runner ("unable to write new index file", unpack timeout); one clean retry is cheap.
