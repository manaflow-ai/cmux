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
    let web = || session.turn().is_some_and(|t| t.control == Control::Web);
    let family = session.read_meta(|m| m.family.clone());
    // Inline images past the model's size are scaled in linear light for every turn: that reads
    // no file (`model_copies::fit_inline`).
    let fitted = crate::model_copies::fit_inline(family.as_deref(), blocks).await;
    let blocks = fitted.as_slice();
    if web() {
        return acp_prompt_blocks(session, blocks);
    }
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

#[cfg(test)]
#[path = "inline_fit_tests.rs"]
mod inline_fit_tests;
