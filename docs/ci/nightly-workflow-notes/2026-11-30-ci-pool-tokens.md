# nightly.yml: "Take a CI pool token over the routing App" (decide, pick-nightly-build-runner, build-nightly-app, pick-nightly-next-signer)

POOL_TOKENS are quota-goblin-9008/9009 (leo-workspace gh-app-roles.json push.actions_secrets), each its own
installation hour: the routing App (manaflow-glaeda-route) is the build controller's, and workflow mints spent it
unseen (2026-11-29 20:40Z: 932/5000 left, 192/min). A token at or under POOL_FLOOR core calls left, or expired, is
passed over; none left mints the routing App as before (cmux#69728).

The four steps carried this text inline; it moved here to keep nightly.yml under its size budget
(tests/test_ci_workflow_file_size.py).
