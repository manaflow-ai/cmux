# Mint the tree request's dispatch token

Where: nightly.yml, the step before "Bundle the cmux-tui client" (`&x46-mint`, in every job that bundles).

The bundle step can wait about 30 min for the cmux-tui tree, then asks for it with `scripts/cmux-next/request-tree-publish.sh`, which dispatches on `GH_TOKEN` (github.token) and then on `GH_TOKEN_SPARES`. The spares were `CI_POOL_TOKEN_1` and `_2`. Those secrets hold one-hour App installation tokens that are re-minted every 15 min, but a job reads its secrets once, when it starts. A job that reaches this step more than an hour after it started therefore holds expired copies.

NIGHTLY 48351372508 (2026-12-09) hit this: github.token answered 403 (rate limit) and both spares answered 401 Bad credentials, so neither dispatch went out and the run failed.

This step mints a cmux-bot App token (actions: write) just before the bundle and puts it first among the spares. It is fresh for the whole wait and has its own hourly quota. `request-tree-publish.sh` skips a token for the rest of the step once it answers 401, and names it in a `CI token expired (HTTP 401)` warning.
