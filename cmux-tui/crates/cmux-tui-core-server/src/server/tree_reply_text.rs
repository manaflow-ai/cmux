//! A `list-workspaces` reply written from its build's shared tree text (`TreeText`, in
//! cmux_tui_core::tree_reply_text, below the server so that `Mux`'s flight holds no server type).

use super::conversation_tabs_wire::TabProjection;
use super::render_service::RenderService;
use cmux_tui_core::Mux;
use std::sync::Arc;

pub(crate) use cmux_tui_core::tree_reply_text::TreeText;

/// A `list-workspaces` reply's data: its build's shared tree text, and the lines its connection
/// had written when it was read (`cmd_workspaces::list_workspaces`).
///
/// `text` is the tree as the connection read the tab kinds when the tree was read
/// (`TabProjection`), so the reply is not parsed to change them. A capability that the connection
/// declares between that read and the send is in force from its next reply.
pub(crate) struct TreeReply {
    pub(crate) text: Arc<TreeText>,
    pub(crate) lines_written_before_read: Option<u64>,
}

/// The `list-workspaces` reply as the tree's text under `projection`, which the concurrent
/// readers of its build that have that projection share.
pub(super) fn list_workspaces_reply_text(
    mux: &Mux,
    render: &RenderService,
    projection: TabProjection,
) -> anyhow::Result<Arc<TreeText>> {
    mux.tree_reply_flight.read_text(
        || super::list_workspaces_tree(mux),
        projection,
        |tree| render.serialize_tree(tree),
    )
}

#[cfg(test)]
#[path = "tree_reply_text_tests.rs"]
mod tests;
