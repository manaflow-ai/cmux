//! Checks of cmux's Rust sources that read the syntax tree with `syn`.
//!
//! Each check here replaced a script that tokenized Rust by hand and kept missing what a grammar
//! sees at once: a `<T as Trait>::Assoc` path split into tokens, a static on the line a
//! `thread_local!` opens, a brace inside a string literal ending a function, an attribute order.
//! A check asks its questions of the tree (items, attributes, macro token trees, spans) and keeps
//! only its own judgement as heuristics.
//!
//! - [`test_hooks`]: no process-wide test hooks in acpmux (cmux#41350), enforced by acpmux's tests.
//! - [`timing_ratio`]: no wall-clock ratio or upper percentile assert in a default-run test
//!   (cmuxterm-hq docs/handbook/timing-on-a-busy-host.md, fix 7), run by hand over a checkout;
//!   [`nextest`] says which tests nextest runs beside others.
//! - [`visible_only`]: lists draw only their visible rows; per-frame work in a draw fn does not
//!   grow with the items it lists. A ratchet (visible_only_known.txt) run by PR CI
//!   (cmux-tui-spec.yml's clippy job, `cmux-source-scan visible-only`).
//! - [`checkout_path`]: no build.rs writes the checkout path into generated source, and a
//!   crate reads CARGO_MANIFEST_DIR at compile time no more often than checkout_path_known.txt
//!   says, so a second worktree restores test units from the compile cache (cmux#78789).
//! - [`rows`]: how a test row or a ratchet's list is held to what a check found (the exact
//!   multiset, duplicates counted).
//!
//! `cmux-source-scan test-hooks|timing-ratio|visible-only ...` runs either over a checkout.

pub mod checkout_path;
pub mod nextest;
pub mod rows;
pub mod source;
pub mod test_hooks;
pub mod timing_ratio;
pub mod visible_only;
