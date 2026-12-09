Closes the remaining RFD 0163 row 34 release-readback gap.

Leo's ask: "the plans are written and essentially done, so build them out and use them; at the very least test, experiment and prototype on them instead of ignoring them."

The Cloudflare relay workflow now:

- builds a release-keyed `manifest.json` beside `SHA256SUMS` and `SOURCE_SHA`;
- publishes every immutable edge object under `cmux-relay/<source-sha>/cloudflare/` in R2;
- passes the manifest URL and digest into staging and production Workers; and
- verifies the published file set, every object digest, `SOURCE_SHA`, and deployed `/version` after each deploy.

`/version` now reports `edge_manifest_url` and `edge_manifest_sha256`, validating that both values are tied to the deployed lowercase source SHA. The verifier and harness live in `cmux-infra` PR #3140 and are consumed here through `.github/ci-infra.pin` at `186ed03afa0a9c88712d82707d8548819e8e498c`.

**Measured:** one harness over 21 rounds, checksum-only p50 `0.002 ms` -> publication-readback p50 `0.021 ms`.

**Bench:** `python3 cmux/scripts/ci/test_verify_edge_publication.py` (3 tests; benchmark output includes both p50 values).

**Validation:** local YAML parse, Python compile, `git diff --check`, verifier harness, and pre-push gate. Managed Rust/workflow CI is the remaining check.

This is a product PR, so it waits for Leo before merge under the repository policy.

agent-identity footer --repo manaflow-ai/cmux
🤖 Generated with [Codex](https://openai.com/codex)

Agent session: [agent session](https://cmux.com/deeplink/agent?id=aid-f57b1143e0647591b02d&model=gpt-6.1-sol)
