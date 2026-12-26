//! Which harness profiles run Particle's inference (`is_particle`), for its release gate.

use super::{Kind, OPENCODE_PROVIDER};

/// The host Particle serves its API on (`https://api.particle.ai/v1`), and every host under it.
const PARTICLE_HOST: &str = "particle.ai";

/// Whether harness profile `id` runs Particle's inference (Particle-1): a profile named for it
/// (`particle`, `particle-2`), an endpoint at Particle's API, or one whose models are Particle's
/// (`particle-ai/particle-1` on cmux's model router, `byo/particle-1` on Particle's own API).
/// `_acpmux/harnesses` and `_mux/connections` mark such a row `particle`, so the app hides every
/// one of them while Particle's release gate (`particleInferenceRelease`) is closed (cmux issue
/// https://github.com/manaflow-ai/cmux/issues/82812: a Particle endpoint the person had added
/// stayed in Settings > Models after the gate closed).
pub fn is_particle(id: &str, profile: &crate::config::HarnessProfile) -> bool {
    profile.models.iter().any(|m| is_particle_model(m.id()))
        || profile.model.as_deref().is_some_and(is_particle_model)
        || serves_only_particle(id, profile)
}

/// Whether harness profile `id` running `model` (`None`: its default) runs Particle's inference.
/// Narrower than [`is_particle`]: a harness that lists Particle beside other models runs it only
/// on a Particle model.
pub fn runs_particle(
    id: &str,
    profile: &crate::config::HarnessProfile,
    model: Option<&str>,
) -> bool {
    let default = || profile.model.as_deref().or_else(|| profile.models.first().map(|m| m.id()));
    serves_only_particle(id, profile)
        || model.filter(|m| !m.is_empty()).or_else(default).is_some_and(is_particle_model)
}

/// Whether model id `model` is Particle's: `particle-1`, alone or at an endpoint the person added
/// (`byo/`), or anything of the provider `particle-ai` behind any router
/// (`openrouter/particle-ai/particle-1`). Another provider's model that is only named alike
/// (`acme/particle-physics`) is not.
pub fn is_particle_model(model: &str) -> bool {
    let model = model.trim().to_ascii_lowercase();
    let own = model.strip_prefix(&format!("{OPENCODE_PROVIDER}/")).unwrap_or(&model);
    named(own) || model.rsplit('/').skip(1).any(|provider| provider == "particle-ai")
}

fn named(name: &str) -> bool {
    let name = name.trim().to_ascii_lowercase();
    name == "particle" || name.starts_with("particle-")
}

/// A profile named for Particle, or an endpoint at Particle's API: every model it runs is
/// Particle's.
fn serves_only_particle(id: &str, profile: &crate::config::HarnessProfile) -> bool {
    if named(id) || profile.family.as_deref().is_some_and(named) {
        return true;
    }
    let base_url = match Kind::of_env(&profile.env) {
        Some(Kind::Anthropic) => profile.env.get("ANTHROPIC_BASE_URL").cloned(),
        Some(Kind::OpenAi) => profile
            .env
            .get("OPENCODE_CONFIG_CONTENT")
            .and_then(|c| serde_json::from_str::<serde_json::Value>(c).ok())
            .and_then(|c| {
                c["provider"][OPENCODE_PROVIDER]["options"]["baseURL"].as_str().map(str::to_owned)
            }),
        None => None,
    };
    base_url
        .and_then(|url| reqwest::Url::parse(url.trim()).ok())
        .and_then(|url| url.host_str().map(str::to_ascii_lowercase))
        .is_some_and(|host| host == PARTICLE_HOST || host.ends_with(&format!(".{PARTICLE_HOST}")))
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "byo_endpoint_particle_tests.rs"]
mod tests;
