//! Each environment's two origins, from `cmux-cloud-environment`'s deployment
//! rows (the ones the guest host and the conversations client already use):
//!
//! - the platform origin serves cmux-platform's HttpApi routes, the ones the
//!   generated [`crate::Client`] calls (`/v1/machines/...`, join tokens,
//!   client config);
//! - the owner API (`cloud-api.cmux.dev`) serves the `cmux.wire/1` ops
//!   ([`crate::ops`]) and the hand-routed `/v1/cloud/...` paths, which it
//!   forwards to the same platform Worker (`PLATFORM_SURFACES=cloud`).
//!
//! The plan folds both into one origin per environment (T1); until then a
//! caller picks by route, not by guess.

use cmux_cloud_environment as env;

/// The variable that names cmux-platform's origin (the hub), for every cmux and acpmux command.
pub const PLATFORM_ORIGIN_ENV: &str = "CMUX_PLATFORM_ORIGIN";
/// Its older name, which the cmux CLI read alone: read only when [`PLATFORM_ORIGIN_ENV`] is
/// unset or empty.
pub const PLATFORM_ORIGIN_ALIAS_ENV: &str = "CMUX_PLATFORM_URL";

/// The platform origin the environment names (`env` reads one variable): `CMUX_PLATFORM_ORIGIN`,
/// else `CMUX_PLATFORM_URL`, trimmed, an empty one unset. The one reading both crates use: with
/// only one of them set, the cmux CLI and acpmux never ask two hubs (Door A timing run,
/// 2026-11-16: acpmux joined the staging hub while chat's account read went to production).
pub fn platform_origin_from(env: impl Fn(&str) -> Option<String>) -> Option<String> {
    for key in [PLATFORM_ORIGIN_ENV, PLATFORM_ORIGIN_ALIAS_ENV] {
        let Some(value) = env(key) else { continue };
        let trimmed = value.trim();
        if trimmed.is_empty() {
            continue;
        }
        let origin = if trimmed.len() == value.len() { value } else { trimmed.to_owned() };
        // The person named this hub (CMUX_PLATFORM_ORIGIN); a redirect off it is still checked.
        // Only an https origin passes: every caller refuses plain http to a remote hub, and a
        // refused origin must not stay allowed (loopback is local to the gate anyway).
        if origin.get(..8).is_some_and(|s| s.eq_ignore_ascii_case("https://")) {
            cmux_egress::allow_named(&origin);
        }
        return Some(origin);
    }
    None
}

/// [`platform_origin_from`] of this process's environment.
pub fn platform_origin_env() -> Option<String> {
    platform_origin_from(|key| std::env::var(key).ok())
}

/// The origin that serves cmux-platform's HttpApi routes (`/v1/machines/...`) for a caller
/// handed `api`: a known owner API's own platform (the owner API forwards only `/v1/cloud/...`
/// and the ops, and answers every `/v1/machines/...` route an empty 404: prod journey run
/// 46112352774, where every exec-router fork got that 404 and ran here), else the platform
/// origin the environment names ([`platform_origin_from`]), else `api` itself (a local stack,
/// or a platform origin already).
pub fn platform_for(api: &str, env: impl Fn(&str) -> Option<String>) -> String {
    if let Some(backend) = Backend::of_owner_api(api) {
        return backend.platform().to_owned();
    }
    platform_origin_from(env).unwrap_or_else(|| api.trim().trim_end_matches('/').to_owned())
}

/// A NEXT Cloud environment.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Backend {
    Production,
    Staging,
    Development,
}

impl Backend {
    /// Reads `production`/`prod`, `staging`, `development`/`dev`.
    pub fn parse(name: &str) -> Option<Self> {
        let trimmed = name.trim();
        if trimmed.eq_ignore_ascii_case("production") || trimmed.eq_ignore_ascii_case("prod") {
            Some(Self::Production)
        } else if trimmed.eq_ignore_ascii_case("staging") {
            Some(Self::Staging)
        } else if trimmed.eq_ignore_ascii_case("development") || trimmed.eq_ignore_ascii_case("dev")
        {
            Some(Self::Development)
        } else {
            None
        }
    }

    /// The name [`Self::parse`] reads back.
    pub fn name(self) -> &'static str {
        match self {
            Self::Production => "production",
            Self::Staging => "staging",
            Self::Development => "development",
        }
    }

    /// cmux-platform's own origin (the HttpApi routes).
    pub const fn platform(self) -> &'static str {
        match self {
            Self::Production => env::PRODUCTION_PLATFORM,
            Self::Staging => env::STAGING_PLATFORM,
            Self::Development => env::DEVELOPMENT_PLATFORM,
        }
    }

    /// The owner API (the `cmux.wire/1` ops and `/v1/cloud/...`).
    pub const fn owner_api(self) -> &'static str {
        match self {
            Self::Production => env::PRODUCTION_API,
            Self::Staging => env::STAGING_API,
            Self::Development => env::DEVELOPMENT_API,
        }
    }

    /// Which backend `owner_api` is, when it is one of the three.
    pub fn of_owner_api(owner_api: &str) -> Option<Self> {
        match owner_api.trim().trim_end_matches('/') {
            env::PRODUCTION_API => Some(Self::Production),
            env::STAGING_API => Some(Self::Staging),
            env::DEVELOPMENT_API => Some(Self::Development),
            _ => None,
        }
    }

    /// Which backend `platform_origin` is, when it is one of the three.
    pub fn of_platform(platform_origin: &str) -> Option<Self> {
        match platform_origin.trim_end_matches('/') {
            env::PRODUCTION_PLATFORM => Some(Self::Production),
            env::STAGING_PLATFORM => Some(Self::Staging),
            env::DEVELOPMENT_PLATFORM => Some(Self::Development),
            _ => None,
        }
    }
}

#[cfg(test)]
#[path = "backend_tests.rs"]
mod tests;
