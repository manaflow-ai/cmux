# Prism-keyed build caching: a small first slice

**Date:** 2026-12-09

## Finding

RFD 0275's useful invariant is that CI is a pure function of declared content,
and that Prism results are addressed by that content rather than by a branch or
commit name. RFD 0275 and RFD 0284 are not present in this checkout, so this note
uses that supplied invariant rather than inventing details for the unavailable
texts.

cmux is not there yet. Its native CI has good mechanisms—canonical build roots,
APFS copy-on-write DerivedData clones, local LRU pruning, and immutable remote
archives—but its reusable unit is usually a large DerivedData generation. Cargo
builds have a persistent `target/` in the Testbox workflow, while the recorded
identity is only `Cargo.lock`, toolchain, and Zig metadata. There was no portable
content key for asking whether a `target/` tree belongs to the exact source and
invocation.

The focused change adds that missing primitive. `cargo-target-cache-key.py`
hashes every Git-tracked file below `cmux-tui/` by relative path and content,
plus the verbose compiler identity, target triple, profile, canonical feature
set, and Rust flags. It deliberately excludes checkout location, untracked build
outputs, and unrelated repository files. It produces a versioned key suitable
for an immutable Prism action-result record; it does **not** yet upload or restore
`target/`.

## Fundamentals and comparison

* Bazel separates an action cache (action digest to result) from a CAS (content
  digest to bytes), and defines an action from command, environment, inputs, and
  output names. That is the right server boundary for Prism, rather than putting
  mutable directories directly behind a branch key. [Bazel remote caching](https://bazel.build/remote/caching)
* Buck2 deliberately speaks the Bazel Remote Execution API and configures action
  cache, CAS, and execution endpoints separately. Prism can start cache-only and
  retain a compatible path to execution. [Buck2 remote execution](https://github.com/facebook/buck2/blob/main/docs/users/remote_execution.md)
* SwiftPM's current cache derives task keys from sources, compiler command lines,
  and imported modules; prefix mapping makes worktrees relocatable. Xcode exposes
  the same direction through `COMPILATION_CACHE_ENABLE_CACHING`. Prism should
  transport the compiler CAS, not reinterpret `.swiftmodule` dependencies.
  [SwiftPM build caching](https://docs.swift.org/main/documentation/packagemanagerdocs/buildcaching/),
  [Xcode build setting](https://developer.apple.com/documentation/xcode/build-settings-reference)
* Cargo documents `target/` as both final and internal intermediate artifacts,
  split by target and profile, and warns that its internal layout can change.
  Therefore a whole-target snapshot must include Cargo/rustc identity and remain
  an optimization, never a durable interface. [Cargo build cache](https://doc.rust-lang.org/cargo/reference/build-cache.html)
* ccache includes source, compiler, and options in its input hash; Gradle likewise
  stresses that an incomplete input declaration causes incorrect hits. The old
  lockfile-only identity was consequently unsafe as a reusable result key.
  [ccache manual](https://ccache.dev/manual/latest.html),
  [Gradle build cache](https://docs.gradle.org/current/userguide/build_cache.html)
* Fine-grained reuse is the eventual target: IRHash reports that textual compiler
  caches miss even when superficial edits preserve generated code. Start with a
  conservative whole-workspace key, measure, then split at Cargo unit or Swift
  frontend-job boundaries instead of weakening correctness.
  [IRHash (USENIX ATC '25)](https://www.usenix.org/system/files/atc25-landsberg.pdf)
* Swift's driver documentation explains why compilation mode and frontend job
  partitioning matter: separate primary-file jobs duplicate parsing and type
  checking. Cache telemetry must therefore include job-level hit and materialize
  time, not just whole-build wall time.
  [Swift compilation model](https://download.swift.org/docs/assets/generics.pdf)

## Proposed Prism shape

1. **Key:** versioned action envelope containing normalized command and relevant
   environment, compiler/SDK/tool identities, target platform, and Merkle roots
   for declared inputs. Never use commit SHA as the correctness key.
2. **Serve:** action records refer to CAS trees. Materialize a private APFS clone
   for DerivedData and writable Cargo targets; keep Swift compiler CAS blobs
   immutable and let the driver validate them. A failed validation is a miss.
3. **Fallback:** exact action key first. Closest-ancestor lookup is an explicitly
   lower-confidence *seed* search over the Git DAG, constrained to the identical
   toolchain/platform/configuration. It may seed incremental state but must not
   claim an action-cache hit.
4. **Eviction:** track last access and physical bytes at the CAS blob level; evict
   action records by LRU, then unreferenced blobs. Protect leased clones and
   in-flight uploads. This avoids counting shared copy-on-write blocks once per
   checkout.
5. **Publication:** build in a private staging directory, verify the declared
   outputs, publish blobs, then atomically publish the action record. Readers are
   read-only; each mutable consumer gets a copy-on-write clone.

## Gaps, ranked by impact

1. **Correct content/action identity (highest).** A stale hit is worse than a
   miss. Swift and Rust need complete, versioned, relocatable keys. This PR lands
   the conservative Cargo workspace key.
2. **Compiler-native Swift CAS transport.** Current whole-DerivedData seeds are
   broad and path-sensitive; centralizing the compiler CAS should reuse module
   and object work across clean builds and worktrees without treating all
   DerivedData as one opaque result.
3. **Action record/CAS service with integrity and trust policy.** Separate metadata
   from blobs, verify digests on download, restrict writers, and make cache
   poisoning auditable.
4. **Safe closest-ancestor seeding.** Walk the first-parent/merge ancestry by
   measured source distance, clone the nearest compatible tree, and always let
   Cargo/XCBuild validate it. Never label this an exact hit.
5. **Blob-aware LRU and leases.** Today's generation-oriented pruning cannot see
   deduplicated physical occupancy or active consumers.
6. **Hit-quality telemetry.** Record exact/ancestor/miss, bytes transferred,
   clone/materialization time, compiler-cache hits, and saved task time. Without
   these, a large archive with a high nominal hit rate can still regress CI.

## Measurement

The behavioral before/after is correctness coverage, not a claimed build-time
speedup. With the prior `Cargo.lock`-only digest, edits to a tracked Rust source,
`rust-toolchain.toml`, or `RUSTFLAGS` changed **0/3** tested identities. The new
test changes **3/3**, while also proving the key is identical in a second clone
and ignores `target/`. On this Linux checkout (1,622 tracked `cmux-tui` files),
two full key computations took 174 ms and 155 ms. A real cache hit measurement
must follow only after restore exists; the next experiment should compare clean
`cargo build -p cmux-tui --locked` with CAS download plus CoW materialization and
report both wall time and bytes.
