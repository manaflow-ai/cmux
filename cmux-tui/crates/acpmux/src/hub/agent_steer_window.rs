//! One admission decision for prompt dispatch and the agent-pair precheck.

use super::*;

impl Hub {
    pub(in crate::hub) async fn defer_automatic_agent_steer(
        &self,
        session: &Session,
        steer: bool,
        explicit: bool,
        agent: bool,
    ) -> bool {
        if !steer || explicit || !agent {
            return false;
        }
        let window = self.config.read().await.agent_steer_window();
        session.turn().is_some_and(|turn| now_ms().saturating_sub(turn.started_at) >= window)
    }
}
