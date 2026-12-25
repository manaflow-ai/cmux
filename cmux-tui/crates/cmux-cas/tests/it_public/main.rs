//! Consolidated integration test binary for `cmux-cas`.
//!
//! Compiling one binary instead of one per `tests/*.rs` file avoids
//! repeated rustc invocations and link steps for each test file.

#[path = "../npm.rs"]
mod npm;
#[path = "../public.rs"]
mod public;
#[path = "../seed.rs"]
mod seed;
