# nightly.yml: staple-app-in-dmg

Moved from .github/workflows/nightly.yml to keep it under its size budget (tests/test_ci_workflow_file_size.py).

"true": the app inside the shipped DMG carries its own staple (two notary rounds).
"false" stapled only the source app; the app in the DMG had none, so
the mounted-app stapler validate failed (run 48510828754, 12-10).
