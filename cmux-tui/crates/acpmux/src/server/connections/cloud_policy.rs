use crate::config;
use crate::routes::{RouteFile, RouteKind};

use super::{serves_cloud, standard_key_endpoint};

/// The revision of the saved credential used by the Cloud consent action.
pub(in crate::server) fn key_revision(file: &RouteFile) -> Option<String> {
    let provider = file.provider();
    match file.kind {
        RouteKind::DirectApiKey => {
            if !serves_cloud("api-key", provider) || standard_key_endpoint(file).is_none() {
                return None;
            }
            let reference = file.secret.as_deref()?;
            Some(config::profiles::content_revision(&format!("{provider}:{reference}")))
        }
        RouteKind::ChatgptPlan
        | RouteKind::ClaudeToken
        | RouteKind::GrokPlan
        | RouteKind::CopilotPlan
        | RouteKind::KimiPlan => {
            let instance = file.credential_instance.as_deref()?;
            let basis = match file.secret.as_deref() {
                Some(secret) => format!("{}:{provider}:{instance}:{secret}", file.kind.as_str()),
                None => format!("{}:{provider}:{instance}", file.kind.as_str()),
            };
            Some(config::profiles::content_revision(&basis))
        }
        _ => None,
    }
}
