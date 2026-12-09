# Swift and Rust fundamentals: findings index (2026-12-09)

Leo: "more reading up on fundamentals... swift/rust... in parallel... the reach work a la prism".

Each note below came out of one Codex Cloud research task. A note gives the primary sources, the measurement, the gaps ranked by impact, and one fix. This index records what happened to each fix.

| Note | Fix | State |
| --- | --- | --- |
| [Swift type-check hot spots](swift-type-checking-hot-spots.md) | `scripts/ci/swift_typecheck_guard.py`: reads `-debug-time-function-bodies` / `-debug-time-expression-type-checking` output and fails on an entry over the budget | In this PR as a tool. The per-PR macOS workflow that would run it was left out because it holds a Mac runner for a full build and saves no minutes. |
| [Swift build settings audit](swift-build-settings-audit.md) | `SWIFT_ENABLE_BATCH_MODE = YES` for the app's Debug configuration | Separate PR. The only measurement is a synthetic Linux one, so the PR waits for an `xcodebuild -showBuildTimingSummary` run on a Mac. |
| [Rust build fundamentals](rust-build-fundamentals.md) | `[profile.dev] opt-level` 1 to 0 for cmux crates | Dropped. Opt-level 1 is a deliberate choice: the comment says opt-level 0 makes the mux-dev render/diff path visibly laggy. The measured gain was 0.12 s on one leaf crate. |
| [Swift–Rust FFI boundary](swift-rust-ffi-boundary.md) | `scripts/check-ffi-interface-stability.py`: a snapshot of the C headers' public bytes | In this PR as a tool. Not yet wired into CI. |
| [Prism content-addressed caching](prism-content-addressed-build-caching.md) | `scripts/cargo-target-cache-key.py` | Separate PR, routed to the warm-build (Prism DerivedData) helper. |
| [Rust daemon runtime](rust-daemon-runtime-fundamentals.md) | Classify control frames without building a `serde_json::Value` | Dropped as written. The diff also deleted `zeroize_json_strings` on responses, which weakens secret hygiene. Redo it keeping the zeroize. |
| Swift main-thread stalls, Swift on Linux | still running | |
