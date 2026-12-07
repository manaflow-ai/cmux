# The model catalog no longer reads the public feed itself

Branch `feat-cmux-next-catalog-no-direct-feed`. User 2026-12-06: "ensure we don't talk directly to
models.dev but we talk to cmux.com which should wrap models.dev". This undoes the direct read of
[2026-11-19-catalog-feed-overlay.md](2026-11-19-catalog-feed-overlay.md).

- `catalog/feed.rs` and `catalog/feed_tests.rs` are gone: no `FEED_URL`, `FeedFetcher` or overlay.
  The daemon reads models only from `fetch.rs` `CATALOG_URL` and `FALLBACK_CATALOG_URL`.
- `catalog/mod.rs`: `State` has no feed fields; `drop_disabled` moved here. `refresh` does one read.
  The summary has no `feedAt`, and a refresh reply has no `feedError` (no client read either).
- `CatalogService::attach_daemon(dir)` is the daemon's wiring (`daemon.rs`), so
  `tests/catalog_rpc.rs` `a_catalog_refresh_reads_only_the_cmux_catalog_servers` runs the same reads
  and checks every host through the egress capture server and the gate's audit.
- The server's publish (`web/services/model-catalog/project.ts`) already lists every model the feed
  rules select. On 2026-12-06 the live catalog (version 30) lacked none of them.
- Cost: each hourly refresh has one conditional GET less, and a changed feed (about 0.7 MB gzip,
  5 MB decoded) is no longer downloaded and parsed. A new model now waits for the next catalog
  publish (the scout runs every 6 h), not at most 1 h.
