# nightly.yml: the-dmg-wait-on-a-shared-runner-the-vm-l

Moved from .github/workflows/nightly.yml to keep it under GitHub's workflow file size limit.

The DMG wait, on a shared runner: the VM legs start once this run's DMG is handed over, so no VM host is held while
the build still signs (run 47727630581: four legs sat 1h43 in await-artifact on their VM hosts with no
VM running). Its name starts with "macos-matrix-nightly ", so `due` and `await-job` count it while it runs.
