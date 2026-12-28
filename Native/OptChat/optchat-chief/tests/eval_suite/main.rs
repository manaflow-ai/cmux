//! Consolidated deterministic eval binary for `optchat-chief` (`chief-evals.yml` / `evals/run.sh`).
//!
//! Compiling the 8 non-fork deterministic `tests/eval_*.rs` suites into one binary avoids
//! 7 redundant ~240 MiB rustc + link invocations on every `chief-evals` and `cargo test` run.
//! Fork-based evals (`eval_assistant_remember_e2e`, `eval_memory_files`) remain standalone.

#[path = "../common/mod.rs"]
mod common;

#[path = "../eval_acp.rs"]
mod eval_acp;
#[path = "../eval_assistant_memory.rs"]
mod eval_assistant_memory;
#[path = "../eval_automations.rs"]
mod eval_automations;
#[path = "../eval_links.rs"]
mod eval_links;
#[path = "../eval_memory_follows_move.rs"]
mod eval_memory_follows_move;
#[path = "../eval_replies.rs"]
mod eval_replies;
#[allow(dead_code)]
#[path = "../eval_tenacity_followup.rs"]
mod eval_tenacity_followup;
#[path = "../eval_upsell.rs"]
mod eval_upsell;
