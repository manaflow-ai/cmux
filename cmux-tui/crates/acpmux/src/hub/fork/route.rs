//! Check the fork's inference route and credentials before copying history or starting a child.

use super::{Hub, RpcError, Session, SessionMeta, Target};
use crate::config::{CLOUD_V2_PROFILE, CMUX_MODELS_MODELS};
use crate::session_env::inference;
use std::collections::BTreeMap;

// A switch can name the model as the picker lists it or with its harness prefix.
fn included_cloud_model(model: &str) -> bool {
    let model = model.strip_prefix("cloud-v2/").unwrap_or(model);
    CMUX_MODELS_MODELS.contains(&model.strip_prefix("claude/").unwrap_or(model))
}

impl Hub {
    pub(super) async fn fork_route_env(
        &self,
        session: &Session,
        parent_meta: &SessionMeta,
        target: Option<&Target>,
        empty: bool,
        mut session_env: BTreeMap<String, String>,
    ) -> Result<BTreeMap<String, String>, RpcError> {
        let next = target.map_or(parent_meta.harness.as_str(), |t| t.agent.as_str());
        inference::fork(&parent_meta.session_env, next, &mut session_env)?;
        // A cross-harness fork opens a fresh bridge. A model id alone would let the
        // bridge infer today's sharing offer before it receives the old transcript.
        if next == CLOUD_V2_PROFILE
            && inference::stored(&session_env).is_none()
            && target.and_then(|t| t.model.as_deref()).is_some_and(included_cloud_model)
        {
            return Err(inference::new_chat());
        }
        // These forks do not carry the source's model connection. Refuse before copying
        // history that the new agent would otherwise replay on the machine's default.
        if !empty
            && target.is_none()
            && ((matches!(
                parent_meta.family.as_deref().unwrap_or(&parent_meta.harness),
                "gemini" | "grok"
            ) && (parent_meta.credential_withdrawn || self.has_delivered_credential(session)))
                || self.uses_local_chatgpt_plan(session).await)
        {
            return Err(crate::hub::credentials::credential_needed());
        }
        Ok(session_env)
    }
}
