# nightly.yml: linux-label

Moved from .github/workflows/nightly.yml to keep it under GitHub's workflow file size limit.
Where: job `check-nightly-app-store-shelf`, before `runs-on: ${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || 'cmux-need-xl' `.

The reserved nightly Linux label on every attempt: acpmux's rustc outgrows a cmux-linux elastic slot (note-52).
