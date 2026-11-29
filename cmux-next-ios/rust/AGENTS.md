# cmux-next-ios/rust agent notes

The iPhone app's Rust: its own Cargo workspace, with its own `Cargo.lock`. It builds about 50 cmux-tui crates by
path (`Cargo.toml` `[workspace.dependencies]`), so their owners change types this workspace uses without compiling
it. The root [AGENTS.md](../../AGENTS.md) and [cmux-next-ios/AGENTS.md](../AGENTS.md) still apply.

## Another workspace's struct: a constructor or a base value, never a full literal

A pub struct a crate outside this folder defines and this workspace builds is `#[non_exhaustive]` with a
constructor, so a field its owner adds does not break the iPhone build (`RacePolicy::new` in cmux-braid-path,
`Hint::default()` then field assignments in cmux-cloud-handlers). When you need to build another such type here,
add `#[non_exhaustive]` and a constructor (or `Default`) to it in its crate, in the same PR, and use that:

```rust
let policy = RacePolicy::new(stagger, attempt, last_attempt, in_flight, attempts);
let mut hint = Hint::default();
hint.machine = machine;
```

Why: #65536 (`Hint.reads_without_wake`), #59215 (`RacePolicy.last_attempt_timeout`) and #54075
(`dial::Connected.overlay`) each passed their own CI and broke TestFlight runs 46190211573, 45887770731,
45894408828 and 45551824552.

## A new path dependency is routed for you

`ios-link-ffi-linux.yml` (`cargo check --workspace --all-targets --locked` here, then the FFI linkage) starts on a
pull request that changes any crate this workspace compiles. Its crate globs in `scripts/ci/pr_router.json` are
generated: after adding or removing a path dependency, run `python3 scripts/ci/ios_rust_route.py write`
(`tests/test_ci_ios_link_ffi_route.py` fails until you do).
