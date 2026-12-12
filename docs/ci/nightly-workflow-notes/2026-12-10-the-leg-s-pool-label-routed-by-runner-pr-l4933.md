# nightly.yml: the-leg-s-pool-label-routed-by-runner-pr

Moved from .github/workflows/nightly.yml to keep it under GitHub's workflow file size limit.

The leg's pool label, routed by runner-preflight (vm_routes), read as that job's output so the fallback check
settles it (VM_LEGS_MAX legs).
