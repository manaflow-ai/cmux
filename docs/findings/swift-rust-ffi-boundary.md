# Swift–Rust FFI boundary: keep the contract small and still

_Measured 2026-12-09 against `feat-cmux-next`._

## Finding

cmux uses cbindgen-style, hand-reviewed C ABIs, not UniFFI, for the macOS app. `cmux-app-ffi` joins the Rust ABIs into one dynamic library while preserving separate Clang modules such as `CCmuxURLInputFFI`. That is the right runtime shape: C is the stable language boundary and one Rust image avoids duplicate runtimes. The weak point is build invalidation. The implementation and its declarations are published in the same `CCmuxAppFFI.xcframework`; changing the binary changes the SwiftPM artifact checksum even when every header byte is identical. Every Swift target importing one of those modules can therefore be reconsidered or rebuilt for a Rust-only implementation change.

The build script currently lists **36 public headers/modules**. The `cmux-app-ffi` manifest directly links **35 Rust crates** (and their transitive graph) into the image. One internal Rust edit can consequently replace the artifact that owns all 36 Swift-visible modules. This is broader than the compiler's actual dependency: Swift needs the module map and header declarations, not Rust implementation bytes.

The hot-path example is substantially better. `cmux_url_input_resolve_typed`, called for each address-bar key, accepts borrowed UTF-8 pointer/length pairs and writes into a Swift-owned buffer. There is no Rust allocation whose ownership crosses the ABI and no `CString` scan. A 65-line, 2,683-byte header exposes five operations. The remaining cost is one UTF-8 validation, policy work, and (only for a resolved URL) one copy into the caller's buffer. It is synchronous, so callers must keep it off unrelated `@MainActor` work even though a keystroke-sized input is appropriate for an inline call.

## Ranked gaps

1. **High — implementation releases invalidate the Swift-visible artifact.** Publish immutable C headers/module maps as a source target (or a separately versioned interface artifact) and load/link the replaceable dylib implementation behind it. A Rust-only release must leave the interface target's content identity unchanged. This reduces rebuild reach without weakening type checking.
2. **High — stability was asserted, not mechanically checked.** A generated header can drift because a Rust type or cbindgen input changed. `scripts/check-ffi-interface-stability.py` now records header count, byte size, per-header hashes, and an aggregate contract hash. CI can compare the 36 headers with a checked-in snapshot; an internal `.rs` edit is a no-op, while any declaration change needs explicit ABI review and an ABI-version bump.
3. **Medium — no end-to-end incremental-build receipt.** Record `xcodebuild -showBuildTimingSummary` (or an XCResult build timeline) after changing only a private Rust function. The acceptance criterion is zero Swift frontend jobs for the interface's dependents. Compare with a deliberate header edit to prove the test can observe invalidation.
4. **Medium — hot calls lack allocation/call-budget benchmarks.** Keep pointer/length plus caller-owned output for per-key/per-frame calls. Add Criterion or `XCTestMetrics` coverage for representative 16 B, 1 KiB, and 1 MiB values, and count allocations. Batch cold JSON operations rather than applying this low-level ABI everywhere.
5. **Low — thread policy is documented locally rather than in one contract.** Mark each operation as pure/any-thread, blocking/background-only, or callback-to-main. Swift wrappers should be nonisolated by default and hop to `@MainActor` only to publish UI state.

## Before/after measurement for this change

The new checker makes the intended rebuild boundary observable without compiling either language:

| Change | Before | After |
| --- | --- | --- |
| Private Rust implementation edit, header unchanged | No automated verdict | Same aggregate interface SHA-256; check passes |
| C declaration edit (`int` → `long` in the regression fixture) | Could ride along with an implementation release | Header byte count/hash changes; check fails until explicitly refreshed |

This is a guardrail, not the full packaging split in gap 1. It prevents silent interface churn and supplies the measurement needed to make that split safely; it does not by itself stop SwiftPM from noticing a new binary checksum.

## Fundamentals and primary sources

- The Swift compiler embeds Clang and imports declarations from a module map/header; this makes a small C module the natural stable seam: [Swift C++ interoperability build setup](https://www.swift.org/documentation/cxx-interop/project-build-setup/).
- Xcode builds explicit modules in dependency order and recommends reducing module variants: [Building your project with explicit module dependencies](https://developer.apple.com/documentation/xcode/building-your-project-with-explicit-module-dependencies).
- Target boundaries and accurate dependency edges determine build parallelism: [WWDC22, “Demystify parallelization in Xcode builds”](https://developer.apple.com/videos/play/wwdc2022/110364/).
- Rust's performance guide recommends measuring allocations and avoiding unnecessary `String`/`clone` work: [The Rust Performance Book, heap allocations](https://nnethercote.github.io/perf-book/heap-allocations.html).
- Cargo fingerprints rebuild a unit when relevant inputs change and otherwise reuse it; the same principle should govern the foreign interface unit: [Cargo build cache](https://doc.rust-lang.org/cargo/reference/build-cache.html).
- Cross-language ownership errors cluster around heap values crossing the boundary, which supports borrowed inputs and caller-owned outputs: Li et al., [“Detecting Cross-Language Memory Management Issues in Rust”](https://www.ndss-symposium.org/wp-content/uploads/2022-66-paper.pdf).

The local measurements come from `cmux-tui/crates/cmux-app-ffi/Cargo.toml`, `scripts/cmux-next/build-app-ffi.sh`, `cmux-tui/crates/cmux-url-input/include/cmux_url_input.h`, and `cmux-tui/crates/cmux-url-input/src/ffi.rs` on `feat-cmux-next`.
