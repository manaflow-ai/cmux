# nightly.yml: fail() { echo "::warning::$1: this job runs its in-tree scripts/ci"; exit 0; }

Fail-soft (Leo, 2026-12-10: "WHY WOULD IT GIVE UP"): a missed fetch never fails the job; it runs its own
checkout's scripts/ci. Runs 48480828322 and others died here on one slow fetch.
