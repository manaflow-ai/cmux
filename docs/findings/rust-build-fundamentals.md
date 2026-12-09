# Rust build fundamentals

_Measured 2026-12-09 on Linux (rustc 1.95.0, Cargo 1.95.0)._

## What the fundamentals say

Cargo's timing report is the right first view: it shows compiler units, codegen,
concurrency, build scripts, and the dependency edges that unblock work on the
critical path ([Cargo timings]). Cargo's development defaults deliberately favor
build speed: incremental compilation is on and an incremental crate uses 256
codegen units; more units increase parallelism at a possible runtime cost
([Cargo profiles]). The Rust Performance Book recommends leaving application
code at optimization level 0 while optimizing dependencies, retaining
incremental compilation, reducing debug information when practical, and using a
fast linker ([build configuration]).

This is the same systems lesson visible in Swift. The [Swift driver design]
splits frontend work so it can be incremental and parallel, while Apple's
[WWDC21 Swift update] measured a one-third build-time reduction by recompiling
less. [WWDC24's build update] makes formerly implicit modules explicit so the
build graph can schedule them in parallel and expose them in logs. In both
toolchains, measure the graph, keep frequently edited code cheap, and spend
optimization on stable dependencies or production artifacts. The broader
compiler literature reaches the same tradeoff: Rust polymorphisation reduces
duplicate monomorphized work and evaluates clean and incremental compilation
separately ([Polymorphisation paper]).

[Cargo timings]: https://doc.rust-lang.org/cargo/reference/timings.html
[Cargo profiles]: https://doc.rust-lang.org/cargo/reference/profiles.html
[build configuration]: https://nnethercote.github.io/perf-book/build-configuration.html
[Swift driver design]: https://github.com/swiftlang/swift/blob/main/docs/Driver.md
[WWDC21 Swift update]: https://developer.apple.com/videos/play/wwdc2021/10192/
[WWDC24's build update]: https://developer.apple.com/videos/play/wwdc2024/10136/
[Polymorphisation paper]: https://davidtw.co/media/masters_dissertation.pdf

## cmux against that guidance

The main Rust workspace has 19 default members and resolver 2. Its release
profile reasonably reserves fat LTO and one codegen unit for shipped artifacts.
Development already keeps incremental compilation and Cargo's high codegen-unit
default, uses line-table-only debug information, disables dependency debug
information, and compiles dependencies at level 3. The gap was the frequently
edited workspace crates: they were also level 1. That makes every changed cmux
crate pay for LLVM optimization even though the optimized dependencies contain
most third-party runtime work.

I ran `cargo build -p cmux-remote-protocol --locked --timings` into separate,
empty target directories, then touched that crate's `src/lib.rs` and repeated
each incremental build three times. The focused crate avoids the unavailable
private Ghostty source while exercising the workspace profile exactly.

| Development profile | Cold wall time | Incremental wall times | Median |
| --- | ---: | --- | ---: |
| cmux crates `opt-level = 1` | 17.453 s | 0.725, 0.791, 0.573 s | 0.725 s |
| cmux crates `opt-level = 0` | 17.060 s | 0.688, 0.596, 0.601 s | 0.601 s |

The change cuts the median edit/build loop by **17.1%** and the isolated cold
build by **2.3%**, while dependencies remain at level 3. These are small samples
of one leaf crate, not a claim about a full `cmux-tui` build. The full-workspace
timing attempt could not run in this checkout because the private
`manaflow-ai/ghostty` submodule returned HTTP 403; hosted verification remains
the appropriate whole-workspace follow-up.

Other observations:

- `cargo tree -d --locked` reports 17 duplicate package-name groups. Material
  version splits include `syn` 2/3, `thiserror` 1/2, `getrandom` 0.2/0.3/0.4,
  `nix` 0.28/0.31, and `bitflags` 1/2. Most are transitive compatibility splits;
  update them opportunistically rather than forcing a risky graph-wide patch.
- `syn`, `serde_derive`, `async-trait`, `tokio-macros`, `thiserror-impl`, and
  `tracing-attributes` make procedural macros a substantial host-side branch.
  Level-3 dependency optimization is appropriate because these tools execute
  during later compiles. The timing report should decide whether replacing any
  macro is worth the source churn.
- Resolver 2 already prevents several unwanted host/target and dev feature
  unifications ([Cargo features]). A `cargo-hakari` workspace-hack can stabilize
  feature sets across different package selections ([Hakari design]), but it
  adds a generated dependency to every member. Measure package-to-package cache
  invalidation before adopting it.
- Cargo 1.91 and newer use lld by default on Linux according to the Rust
  Performance Book; macOS's default linker is already fast. An explicit linker
  override would add configuration without improving these supported defaults.
- CI restores Cargo artifacts with `Swatinem/rust-cache`. `sccache` could share
  individual compiler results across otherwise separate target directories, but
  it also adds a service and cache-key failure mode. First collect cache miss and
  transfer data; don't layer it over the existing artifact cache on assumption.
- `split-debuginfo` is platform-specific and Cargo already defaults to unpacked
  debug information on macOS. With only line tables enabled here, changing it is
  lower leverage than avoiding optimization of edited crates.

[Cargo features]: https://doc.rust-lang.org/cargo/reference/features.html#feature-resolver-version-2
[Hakari design]: https://docs.rs/cargo-hakari/latest/cargo_hakari/about/index.html

## Ranked gaps

1. **High — optimize our development crates only when running production-like
   code.** Set workspace crates to level 0 and retain level 3 for dependencies.
   This PR fixes it; the focused incremental median improved 17.1%.
2. **Medium — capture full hosted timing artifacts.** Persist Linux and macOS
   `--timings` reports for a clean build and a representative leaf edit. This
   will identify whether `ghostty-vt-sys`, `cmux-tui-core`, `iroh`, or a proc
   macro actually gates the critical path instead of guessing from crate size.
3. **Medium — quantify feature-set churn before adding Hakari.** Compare timing
   unit feature lists for common `-p` selections and adopt a workspace-hack only
   if the same dependencies repeatedly rebuild with different features.
4. **Low/medium — converge duplicate dependency majors during normal upgrades.**
   Start with splits that occur on the measured critical path; avoid lockfile
   churn solely to reduce the raw duplicate count.
5. **Low — evaluate sccache after artifact-cache telemetry exists.** It is most
   promising for isolated CI jobs, not a warm local incremental loop.
6. **No current gap — codegen units, incremental mode, debug information, and
   linkers.** Current profile defaults and supported platform linkers already
   match the primary guidance; pinning them would reduce Cargo's ability to
   improve its defaults.
