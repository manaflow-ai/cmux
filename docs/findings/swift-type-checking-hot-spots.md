# Swift type-checking hot spots

**Date:** 2026-12-09
**Scope:** the `CmuxNext` Swift package; Rust build guidance is included only to
keep the same measurement discipline across the app/daemon boundary.

## Fundamentals and method

Swift's compiler performance guide defines
`-debug-time-function-bodies` and `-debug-time-expression-type-checking` as the
front-end timers for reducing a slow input to a function and then an expression.
It also cautions that these timers measure type checking, not other compiler
phases.[^swift-performance] WWDC20 explains why SwiftUI's nested generic call
sites rely heavily on contextual inference, overload resolution, and constraint
solving; explicit annotations add constraints that can make an ambiguous search
smaller.[^wwdc20] WWDC18's build session recommends measuring first, changing a
single factor, and comparing clean builds.[^wwdc18]

The new lane follows that advice: it performs one package build with both
front-end timers, sorts all `CmuxNext` records, prints the 30 slowest, and rejects
any function or expression above 100 ms. The parser deliberately requires at
least one timing record, so a misspelled/removed compiler flag cannot turn the
guard green.

For comparison, Rust's performance book recommends `-Zself-profile` and
`summarize` when compiler time itself is the question,[^rust-perf] while Cargo's
stable `--timings` report identifies slow compilation units and the dependency
critical path.[^cargo-timings] These are complementary, not substitutes for the
Swift expression timers. The compiler literature explains the underlying risk:
ad-hoc overloading can create a large variational search space, and Swift is one
of the evaluated systems that can time out on larger overload benchmarks.[^overloading]

## Measurement

The supplied checkout does not contain `Packages/macOS/CmuxNext/Package.swift`
or its `Sources` tree (only `Tests/CmuxNextAppTests/SidebarFleetScaleBenchTests.swift`
is present), so a truthful local list of 30 production functions and expressions
cannot be produced from this checkout. In particular, the reported
`ScrollEdgeFade.swift:256` expression is absent, so this change does not claim a
fabricated before/after compiler number for it.

The executable parser fixture establishes the guard boundary:

| Input | Before this change | After this change |
| --- | --- | --- |
| `101.0ms B.swift:2:1 g()` at a 100 ms budget | no repository check; accepted | exit 1 and identify `B.swift:2:1` |
| log with no timing records | no repository check; accepted | exit 2 (measurement invalid) |

On `feat-cmux-next`, the macOS lane is the source of record for the requested
top-30 list and real before/after values. The exact command is encoded in the
workflow rather than copied into prose, so the reported list and the enforcing
build cannot drift.

## Gaps, ranked by impact

1. **No enforced expression/function budget (highest impact, fixed here).** A
   pathological expression can land unnoticed until a clean build or until the
   solver emits “unable to type-check in reasonable time.” The new 100 ms guard
   makes the measured compiler output the policy input.
2. **Known `ScrollEdgeFade.swift:256` solver blow-up (high impact, not measurable
   in this checkout).** On the branch containing that file, split the view
   expression into typed intermediate values or small concrete subviews, then
   record the same expression before and after under the lane. This is preferable
   to broad `AnyView` erasure because it narrows inference without losing static
   structure.
3. **No checked-in longitudinal baseline (medium impact).** The hard ceiling
   prevents new severe hot spots, but it does not detect a 20 ms expression
   becoming 90 ms. Persist normalized records for a stable toolchain only after
   runner/toolchain variance has been quantified.
4. **No equivalent Rust compile profile in this study (lower impact for this
   topic).** Run Cargo timings first and self-profile only the critical crates;
   do not infer Rust front-end costs from the Swift lane.

[^swift-performance]: Swift compiler, [“Compiler Performance”](https://github.com/swiftlang/swift/blob/main/docs/CompilerPerformance.md).
[^wwdc20]: Apple, [WWDC20: “Embrace Swift type inference”](https://developer.apple.com/videos/play/wwdc2020/10165/).
[^wwdc18]: Apple, [WWDC18: “Building Faster in Xcode 10”](https://developer.apple.com/videos/play/wwdc2018/408/).
[^rust-perf]: Rust project, [“Profiling the compiler”](https://rustc-dev-guide.rust-lang.org/profiling.html).
[^cargo-timings]: Cargo Book, [“Reporting build timings”](https://doc.rust-lang.org/cargo/reference/timings.html).
[^overloading]: Beneš et al., [“The Simple Essence of Overloading”](https://pl.cs.uni-tuebingen.de/publications/benes2025overloading.pdf).
