// Dedicated crate root for `cmux-tui-hotpatch` (in `crates/cmux-tui/src/` so
// all `mod` / `#[path]` / `crate::` paths resolve identically to `main.rs`
// without triggering Cargo's duplicate target path warning).
include!("main.rs");
