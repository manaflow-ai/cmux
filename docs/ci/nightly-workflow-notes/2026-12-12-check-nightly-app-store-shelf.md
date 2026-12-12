# 2026-12-12-check-nightly-app-store-shelf

Above `- name: Checkout build ref` (job `check-nightly-app-store-shelf`) in `.github/workflows/nightly.yml`.

Why: nightly 47451759537 (2026-12-05): this job's checkout died on a loaded runner ("unable to write new index file", unpack timeout); one clean retry is cheap.
