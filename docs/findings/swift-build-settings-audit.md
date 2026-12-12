# Swift build settings audit

**Date:** 2026-12-09
**Scope:** `cmux.xcodeproj`, the macOS app, and Swift packages under `Packages/macOS`

> **Correction (2026-12-09):** do not turn batch mode on while the compile cache is on. `SWIFT_ENABLE_BATCH_MODE = YES` is the confirmed trigger of the Xcode 27.2 compile-cache replay crash (manaflow-ai/cmux#78556), and the PR that set it (#78443) was closed. The change recommended below is not recommended with the cache on. It would only be worth revisiting for builds with the compile cache off, and only after a measured `xcodebuild -showBuildTimingSummary` win there.

## Result

The highest-impact local mistake was the cmux app target explicitly disabling
Swift batch mode in Debug. The target has 2,780 Swift entries in its Sources
build phase, so single-primary compilation makes the driver eligible to launch
one frontend job per invalidated file. Batch mode keeps incremental compilation,
but groups the invalidated primary files into a much smaller number of frontend
jobs. This change sets `SWIFT_ENABLE_BATCH_MODE = YES` for the app's Debug
configuration; Release remains whole-module optimized.

This conclusion follows the Swift compiler's description of the three modes:
single-file primary mode runs one frontend for each source, batch mode groups
primary files (normally around available parallelism), and whole-module mode
uses one frontend but gives up incremental compilation. The compiler guide
explicitly says that non-optimized whole-module compilation is not recommended
because of that tradeoff. [Swift compiler performance guide](https://github.com/swiftlang/swift/blob/main/docs/CompilerPerformance.md#primary-file-with-and-without-batching-vs-wmo)

## Before and after

Because this checkout cannot run Xcode, the project
itself was not timed here. Two measurements make the size and direction of the
change explicit:

| Measurement | Before | After |
| --- | ---: | ---: |
| Debug app settings that disable batch mode | 1 | 0 |
| Debug app settings that enable batch mode | 0 | 1 |
| Eligible frontend jobs for a full 2,780-file app-target compile | up to 2,780 | grouped into batches |

As a compiler-level check, Swift 6.2.4 on a 3-vCPU host compiled a
generated 300-file module three times in each mode (`swiftc -j 3`, clean output
each run). Disabling batch mode took **6.584, 6.518, and 6.455 seconds** (median
**6.518 s**); enabling it took **0.521, 0.515, and 0.549 seconds** (median
**0.521 s**), or **12.5x faster** in this deliberately parse-heavy fixture.
This is a mechanism check, not a claim that the macOS app will improve by 12.5x.
The next macOS nightly should compare a clean Debug build and a one-file edit
with `xcodebuild -showBuildTimingSummary` on identical hardware and DerivedData.

## Audit against the fundamentals

### Compilation mode and batch mode

- **Debug/DEV:** The project-level defaults are `-Onone`, `ONLY_ACTIVE_ARCH =
  YES`, DWARF, and testability. No Debug configuration requests whole-module
  compilation, which preserves the compiler driver's cross-file incremental
  dependency analysis. The app target nevertheless opted out of batching. That
  was the top gap and is fixed here.
- **Release/nightly:** The project, CLI, and tunnel extension explicitly use
  `SWIFT_COMPILATION_MODE = wholemodule` with `-O`. That is appropriate for
  optimized release output and does not slow the edit/build loop. Apple's Swift
  team explains why the compilation pipeline and available cores matter in
  [What's New in Swift (WWDC18)](https://developer.apple.com/videos/play/wwdc2018/401/?time=2027),
  while [Demystify parallelization in Xcode builds (WWDC22)](https://developer.apple.com/videos/play/wwdc2022/110364/)
  explains that target dependencies and build phases also bound parallelism.

### Explicit modules and compilation caching

- `SWIFT_ENABLE_EXPLICIT_MODULES` is not overridden. Xcode 16 and later exposes
  Swift and Clang module work to the build system, allowing earlier scheduling,
  better parallelism, and reuse of module variants. This is the default for new
  projects, but an inherited default is hard to audit across the supported Xcode
  versions. Verify the resolved value with `xcodebuild -showBuildSettings` on
  Xcode 16.2 and the nightly toolchain before pinning it. Apple's primary
  references are [Building your project with explicit module dependencies](https://developer.apple.com/documentation/xcode/building-your-project-with-explicit-module-dependencies)
  and [Demystify explicitly built modules (WWDC24)](https://developer.apple.com/videos/play/wwdc2024/10171/).
- No compilation-cache setting is pinned. Treat this as an experiment rather
  than blindly adding a key: record cache hits/misses and clean/incremental wall
  time on the actual nightly Xcode, and ensure CI cache paths are durable. The
  build-systems literature separates dependency scheduling from the decision to
  reuse prior work; both correctness and invalidation behavior matter, not just
  a nominal cache switch. [Mokhov, Mitchell, and Peyton Jones, *Build Systems à
  la Carte* (ICFP 2018)](https://doi.org/10.1145/3236774)

### Debug information, testability, and library evolution

- Debug uses `DEBUG_INFORMATION_FORMAT = dwarf`; Release uses
  `dwarf-with-dsym`. This avoids a Debug dSYM packaging step while retaining a
  symbol archive for shipped/nightly builds.
- `ENABLE_TESTABILITY = YES` is project-level Debug only. Release does not enable
  it, so release optimization is not constrained merely to support `@testable`.
- `BUILD_LIBRARY_FOR_DISTRIBUTION` is absent. That is correct for source-built,
  in-repository packages: library evolution and `.swiftinterface` emission serve
  binary distribution compatibility, which these internal modules do not need.

### Package product types

There are 63 macOS package manifests. Most library products omit a type, letting
SwiftPM choose the linkage; the three `CmuxSimulator` products explicitly choose
static linkage. Changing the whole graph to dynamic libraries only in Debug
could reduce the final app link, but it also adds framework link/embed/sign work
and changes launch-time loading. Swift manifests cannot condition a product's
type on Xcode's Debug configuration cleanly. First use the Xcode build timeline
to determine whether compilation or the final link is now critical, then trial
dynamic linkage on one high-fan-out leaf package rather than changing all 63.

### Linker

The project does not request the classic linker. Xcode 15 made its new linker
the default for macOS and reports substantially faster static linking, so cmux
already takes the modern path rather than opting out. The supported macOS 14
deployment target is also beyond the early compatibility workaround described
in the [Xcode 15 release notes](https://developer.apple.com/documentation/xcode-release-notes/xcode-15-release-notes#Linking).
Do not add a private or obsolete `LD_USE_LD` spelling merely to restate the
toolchain default; inspect the link command in a nightly build log instead.

## Gaps ranked by expected impact

1. **Fixed — Debug batch mode was disabled (high).** This multiplied parsing and
   frontend process overhead in the 2,780-file app target, directly affecting
   clean and broad incremental Debug builds.
2. **Measure and pin explicit modules if resolved values differ (medium-high).**
   The package-heavy graph should benefit, but inherited behavior must be checked
   on both supported Xcodes before adding a project-wide override.
3. **Evaluate compilation caching on persistent nightly workers (medium).** A
   cache can help repeated branch/nightly work, but only measured hit rates and
   correct invalidation justify the storage and configuration cost.
4. **Profile package linkage and the final link (medium).** Try a dynamic Debug
   product only if the timeline shows the final static link is critical; retain
   static/automatic linkage for Release unless runtime and packaging evidence
   supports a change.
5. **Keep the current WMO, DWARF/dSYM, testability, evolution, and linker choices
   (low/no gap).** Their configuration matches the intended Debug/Release split.

## Rust side of the same measurement discipline

No Rust setting changes belong in this focused PR. For follow-up work, Cargo's
stable `--timings` report shows crate concurrency and critical paths, while the
Rust Performance Book recommends checking generics, large crates, proc macros,
linking, and profile choices rather than guessing. Use those reports on
`cmux-tui/crates`, `acpmux`, and the FFI before changing codegen units or linker
settings. [Cargo build timings](https://doc.rust-lang.org/cargo/reference/timings.html),
[Cargo build-performance guide](https://doc.rust-lang.org/cargo/guide/build-performance.html),
[Rust Performance Book: compile times](https://nnethercote.github.io/perf-book/compile-times.html)
