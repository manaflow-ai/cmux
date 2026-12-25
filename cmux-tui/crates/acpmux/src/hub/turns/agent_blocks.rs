//! Part of `Hub` turns; see `hub/turns.rs`.

use super::*;

/// What the agent of `session` is sent for `blocks`: model-sized copies of its large images
/// (`model_copies.rs`), then [`acp_prompt_blocks`]. No copy is made, or kept, for a turn a remote
/// device controls: it is read from this machine's disk as the prompt's sender, who was local.
pub(in crate::hub) async fn agent_blocks(
    hub: &Hub,
    session: &Session,
    blocks: &[Value],
) -> Result<Vec<Value>, RpcError> {
    let filtered: Vec<_>;
    let blocks = if session.read_meta(super::super::inbox::chief_relay)
        && blocks.iter().any(crate::prompt_context::is_context)
    {
        filtered =
            blocks.iter().filter(|b| !crate::prompt_context::is_context(b)).cloned().collect();
        filtered.as_slice()
    } else {
        blocks
    };
    let web = || session.turn().is_some_and(|t| t.control == Control::Web);
    if web() {
        return acp_prompt_blocks(session, blocks);
    }
    let family = session.read_meta(|m| m.family.clone());
    let copied = crate::model_copies::add(&session.id, family.as_deref(), blocks).await;
    // Tests only: a Stop or a remote device comes while the copies are made.
    #[cfg(test)]
    {
        let seam = hub.copy_seam.lock().unwrap_or_else(|e| e.into_inner()).take();
        if let Some((arrived, release)) = seam {
            let _ = arrived.send(());
            let _ = release.await;
        }
    }
    #[cfg(not(test))]
    let _ = hub;
    acp_prompt_blocks(session, if web() { blocks } else { &copied })
}

impl Hub {
    /// Runtime-only additions belong to a model prompt, never a
    /// forwarded Home message or a turn resumed by the harness itself.
    pub(super) async fn add_model_context(
        &self,
        session: &Arc<Session>,
        control: Control,
        text: &str,
        turn_id: &str,
        person: bool,
        blocks: &mut Vec<Value>,
    ) {
        // The files the prompt names, read into this message, last, after the cached prefix
        // (`prefetch.rs`). Not into a resumed turn, a remote device's or a slash command.
        if control != Control::Web && super::super::forum::slash_command(blocks).is_none() {
            self.prefetch_into(session, text, turn_id, blocks).await;
        } else {
            *session.prefetch.lock().unwrap_or_else(|e| e.into_inner()) = None;
        }
        // A person's first prompt that is a task asks for a plan and a stop (`plan_first.rs`).
        if person
            && session.meta.lock().unwrap_or_else(|e| e.into_inner()).turn_count == 1
            && super::super::forum::slash_command(blocks).is_none()
            && let Some(block) = super::super::plan_first::start(&session.id, turn_id, text)
        {
            blocks.push(block);
        }
        // A turn rule that matches this prompt, and the end rule the last turn left (`turn_rules.rs`).
        if let Some(said) = self.turn_rules_start(session, text) {
            blocks.push(
                json!({"type": "text", "text": said, "_meta": {"acpmux": {"context": true}}}),
            );
        }
        // What a sidecar rule found at the last turn's end, said once (`sidecars.rs`).
        if let Some(said) = self.sidecars_start(session) {
            blocks.push(
                json!({"type": "text", "text": said, "_meta": {"acpmux": {"context": true}}}),
            );
        }
    }
}
