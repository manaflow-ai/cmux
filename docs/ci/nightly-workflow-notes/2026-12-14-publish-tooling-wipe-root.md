This job unpacks scripts/ci under .publish-tooling (its run's scripts,
the host mirror or the tooling checkout), never at the workspace root,
so the shared wipe step's root path is missing here (exit 127).
