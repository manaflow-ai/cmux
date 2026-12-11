# nightly.yml: a-failed-checkout-gets-one-clean-retry-b

Moved from .github/workflows/nightly.yml to keep it under GitHub's workflow file size limit.

A failed checkout gets one clean retry below: on 2026-12-05 an xfs stall on the runner work disk made git
exit 128 ("unable to write new index file") in the nightly App Store shelf job.
