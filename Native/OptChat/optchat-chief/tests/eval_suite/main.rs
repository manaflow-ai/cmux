//! Consolidated deterministic eval binary for `optchat-chief` (`chief-evals.yml` / `evals/run.sh`).
//!
//! Compiling all 10 deterministic `tests/eval_*.rs` suites into one binary avoids
//! redundant rustc + link invocations on every `chief-evals` and `cargo test` run.

#[path = "../common/mod.rs"]
mod common;

#[path = "../eval_acp.rs"]
mod eval_acp;
#[path = "../eval_assistant_memory.rs"]
mod eval_assistant_memory;
#[cfg(unix)]
#[path = "../eval_assistant_remember_e2e.rs"]
mod eval_assistant_remember_e2e;
#[path = "../eval_automations.rs"]
mod eval_automations;
#[path = "../eval_links.rs"]
mod eval_links;
#[cfg(unix)]
#[path = "../eval_memory_files.rs"]
mod eval_memory_files;
#[path = "../eval_memory_follows_move.rs"]
mod eval_memory_follows_move;
#[path = "../eval_replies.rs"]
mod eval_replies;
#[allow(dead_code)]
#[path = "../eval_tenacity_followup.rs"]
mod eval_tenacity_followup;
#[path = "../eval_upsell.rs"]
mod eval_upsell;
