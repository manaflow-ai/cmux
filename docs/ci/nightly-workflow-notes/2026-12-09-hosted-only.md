# nightly.yml: hosted-only

Moved from .github/workflows/nightly.yml to keep it under GitHub's workflow file size limit.
Where: job `nightly-next-one`, before `- name: Checkout build ref`.

GitHub-hosted only: this job runs for the nightly-next track, where an owned Mac takes the warm checkout below.
