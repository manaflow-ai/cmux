# Rust daemon runtime fundamentals

Date: 2026-12-09. Scope: the Rust daemon/app transport present in this checkout
(`cmux-tui` machine-provider client), with an explicit measurement plan for the
requested `acpmux`/chat path that is absent here. This is a deliberately short
audit: optimize measured paths, not mutex brands.

## What the fundamentals say

* Tokio's [shared-state guidance](https://tokio.rs/tokio/tutorial/shared-state)
  recommends an ordinary mutex for short, non-`await` critical sections and an
  owner task/message-passing design for work that would otherwise hold a lock
  across `.await`. Its [channel guide](https://tokio.rs/tokio/tutorial/channels)
  uses bounded `mpsc` specifically so a producer waits when the consumer cannot
  keep up. `spawn_blocking` is for bounded blocking work; Tokio warns that its
  blocking queue grows without a bound unless the application limits CPU work
  ([API documentation](https://docs.rs/tokio/latest/tokio/task/fn.spawn_blocking.html)).
* The [Rust Performance Book](https://nnethercote.github.io/perf-book/heap-allocations.html)
  says allocations are often worth removing only after profiling, and recommends
  borrowing, reusing buffers, and avoiding intermediate collections. Cargo's
  primary [`cargo bench` documentation](https://doc.rust-lang.org/cargo/commands/cargo-bench.html)
  establishes the release-profile benchmark entry point; latency work should
  retain raw samples so p50 and p99 do not get hidden by a mean.
* Swift's compiler [optimization guide](https://github.com/swiftlang/swift/blob/main/docs/OptimizationTips.rst)
  likewise starts with optimized builds and measurement, then calls out ARC,
  copy-on-write, and generic specialization rather than folklore. Apple's
  [WWDC25 “Improve memory usage and performance with Swift”](https://developer.apple.com/videos/play/wwdc2025/312/)
  connects fewer transient allocations with both lower memory and less work.
  That matters at the app boundary too: removing a Rust-side copy only to rebuild
  the same tree in Swift is not an end-to-end win.
* Dean and Barroso's [*The Tail at Scale*](https://research.google/pubs/the-tail-at-scale/)
  explains why interactive services must report tail latency and control queues,
  not merely optimize average throughput. Backpressure is therefore a latency and
  memory-safety property, not just an implementation detail.

## Measurement and code audit

The supplied commit is `76e1cb6d3261359be688cee93cc8422fd2a5011d`.
It does **not** contain `cmux-tui/crates/acpmux` or the `session/new` server path,
so an honest daemon-to-app chat-turn/session-new p50 and p99 cannot be produced
from this tree. The checkout also forbids local Cargo execution and requires the
hosted verifier to run an exact pushed commit. Do not substitute synthetic JSON
timings for those two end-to-end numbers.

For the daemon/app control path that is present, inspection found that every
provider event was first decoded into `serde_json::Value`, then decoded again
with `serde_json::from_value`. A large event therefore allocated an intermediate
JSON tree and traversed it twice. Responses also built that tree merely to read
their `id`. The focused change replaces the first pass with a borrowing
discriminator that skips the body, then directly deserializes an event once.
Its regression tests use a 256 KiB event and prove response IDs point into the
input buffer rather than a new `String`.

### End-to-end protocol to run on the requested base

Use one optimized, pinned daemon/app pair; warm it with 100 operations, then
record 10,000 monotonic timestamps at (1) daemon enqueue and app receive for a
chat turn event and (2) request write and response receive for `session/new`.
Run once at idle and once with a deliberately stalled app reader. Report p50,
p99, maximum resident set size, queue high-water mark, payload bytes, machine,
toolchain, and commit. Repeat the identical capture before and after the patch;
the stalled-reader run is the backpressure discriminator. Keep serialization
microbenchmarks separate from these end-to-end results.

## Gaps, ranked by expected impact

1. **Missing end-to-end latency/queue instrumentation (highest).** The requested
   p50/p99 and queue high-water marks cannot be recovered after the fact. Add
   correlation IDs and monotonic timestamps at the two boundaries above before
   making broader runtime changes.
2. **Redundant dynamic JSON decoding on large event frames (fixed here for the
   available daemon/app path).** This adds allocation and CPU in proportion to
   message size and directly worsens p99 during transcript bursts.
3. **Backpressure must be demonstrated, not inferred.** Audit every event lane
   for a finite capacity and an explicit full policy (wait, coalesce, or reject);
   fail a test if a stalled consumer permits unbounded resident growth.
4. **Blocking-work budgets.** Inventory filesystem, process, compression, and
   large-serde work inside async tasks. Move genuinely blocking operations to a
   bounded worker path; do not turn every short critical section into an async
   mutex.
5. **Lock contention evidence.** Record wait/hold histograms before changing
   `std::sync::Mutex` to `parking_lot` or `tokio::sync::Mutex`. Prefer shrinking
   the critical section or single-owner state when contention is real.
6. **Allocation and serde budgets.** Add representative large-message benches,
   allocation counts, and retained baselines. Reuse buffers and deserialize into
   typed borrowed structures where the wire schema permits it.

The next patch on `feat-cmux-next` should first land the measurement hooks, run
the protocol above, and only then select the largest measured contributor in
`acpmux`; this note intentionally does not claim numbers that this checkout
cannot generate.
