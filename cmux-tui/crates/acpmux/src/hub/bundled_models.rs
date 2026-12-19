//! Part of `model_probe.rs`. The model lists acpmux ships for agents whose own list
//! arrives late: shown at once, before this machine's agent has answered once.
//!
//! Antigravity's `agy acp` names its models only in a live `session/new`, and its probe can wait
//! minutes behind the other harnesses' checks at a cold start; until then the picker's Antigravity
//! tab read "No models yet" (2026-12-16). A machine that probed it before serves that answer from
//! disk (`AcpCache`, `serve_acp_cache`); a machine that never did (a new install, a tagged dev
//! build's own home) serves this list instead, as t3code ships its model manifest. It is served
//! stale (`ListTag::Disk`), so the probe still runs, and the agent's first answer replaces it
//! whole (`ModelLists::put_acp_with`): a model `agy` no longer offers never stays pickable. It is
//! never written to disk (`keep_probed_models_in`).
//!
//! The ids are `agy`'s own, as its model option names them (cmux#57125: a catalog list `agy` did
//! not offer was pickable and the chat never ran): `agy` 1.5's `session/new`, read 2026-12-16 with
//! a signed-in account. Its `availableModels` names each level as its own id
//! (`gemini-4-neon-high`); acpmux folds those into the model's levels
//! (`model_catalog::variant_efforts`), as kept here.

use crate::config::HarnessProfile;
use crate::live_models::AcpModelList;

/// `agy`'s model option, in its order: (id, name).
const ANTIGRAVITY_MODELS: &[(&str, &str)] = &[
    ("gemini-4-neon", "Gemini 4 Neon"),
    ("gemini-4-carbon", "Gemini 4 Carbon"),
    ("gemini-4-hydrogen", "Gemini 4 Hydrogen"),
    ("gemini-pro-orchestrator-neon", "Orchestrator (Neon)"),
    ("gemini-pro-orchestrator", "Orchestrator (Carbon)"),
    ("gemini-pro-orchestrator-argon", "Orchestrator (Argon)"),
    ("claude-opus-5-5", "Claude Opus 5.5"),
    ("claude-sonnet-5-5", "Claude Sonnet 5.5"),
];

/// Each model's reasoning levels, as `agy`'s `availableModels` names them.
const ANTIGRAVITY_EFFORTS: &[(&str, &[&str])] = &[
    ("gemini-4-neon", &["low", "medium", "high", "xhigh"]),
    ("gemini-4-carbon", &["low", "medium", "high"]),
    ("gemini-4-hydrogen", &["low", "medium", "high", "xhigh"]),
    ("claude-opus-5-5", &["low", "medium", "high"]),
    ("claude-sonnet-5-5", &["low", "medium", "high"]),
];

/// Whether profile `name` runs Antigravity's `agy acp`: its family, or its program.
fn runs_antigravity(name: &str, profile: &HarnessProfile) -> bool {
    crate::config::derive_family(name, profile) == "antigravity"
        || profile
            .argv
            .first()
            .and_then(|program| std::path::Path::new(program).file_name())
            .is_some_and(|program| program == "agy")
}

/// The list acpmux ships for ACP profile `name`, if any (module docs).
pub(super) fn bundled_acp_list(name: &str, profile: &HarnessProfile) -> Option<AcpModelList> {
    if profile.kind != crate::config::HarnessKind::Acp || !runs_antigravity(name, profile) {
        return None;
    }
    Some(AcpModelList {
        models: ANTIGRAVITY_MODELS
            .iter()
            .map(|(id, name)| ((*id).to_owned(), (*name).to_owned()))
            .collect(),
        efforts: ANTIGRAVITY_EFFORTS
            .iter()
            .map(|(id, levels)| {
                ((*id).to_owned(), levels.iter().map(|level| (*level).to_owned()).collect())
            })
            .collect(),
        bundled: true,
        ..Default::default()
    })
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "bundled_models_tests.rs"]
mod tests;
