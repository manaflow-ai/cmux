//! Check the fork's inference route and credentials before copying history or starting a child.

use super::{Hub, RpcError, Session, SessionMeta, Target};
use std::collections::BTreeMap;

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
        crate::session_env::inference::fork(&parent_meta.session_env, next, &mut session_env)?;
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
