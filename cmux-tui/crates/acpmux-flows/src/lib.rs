//! The decisions of acpmux's user flows, as pure state machines: (state, event) -> (state,
//! effects), with no IO, no clock and no async runtime. acpmux runs the IO around them (a CLI, an
//! HTTP poll, a timer) and asks these machines what the person sees next, so a regression in a
//! flow is caught by a millisecond test here instead of on a person's Nightly (Leo, 2026-12-15:
//! "apparently there were some model picker signup regressions/couldnt connect? let's also think
//! ab how we can rapidly test regressions? for things like those. like fast-path functions in
//! milliseconds?").
//!
//! - [`probe_retry`]: model picker load. A harness's model probe and its retries: Checking while
//!   a retry is pending, Unavailable once every try failed, a sign-in refusal at once.
//! - [`offer_wait`]: sign-in. Waiting for an agent CLI's sign-in page and code, and which
//!   refusal a start answers when none came.
//! - [`device_poll`]: connect. A provider's device-code token poll (GitHub Copilot, SuperGrok,
//!   Kimi Code): how long to wait, when to retry, and which failure stands.
//! - [`account`]: account switch and every account's sign-in state, laid over its files.
//!
//! [`harness`] is the contract-test kit: a [`harness::FakeTransport`] of canned answers and a
//! [`harness::VirtualClock`]. Each flow's contract test is `tests/<flow>.rs`; the fast tier runs
//! them all on every pull request under a 1 s budget (`check_budget.py`, the
//! "acpmux flow contracts" entry of `scripts/cmux-next/fast-tier.json`).

pub mod account;
pub mod device_poll;
pub mod harness;
pub mod offer_wait;
pub mod probe_retry;
