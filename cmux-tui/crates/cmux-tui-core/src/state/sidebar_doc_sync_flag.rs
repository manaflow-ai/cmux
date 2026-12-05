//! The pin flag (`workspace-pin-v1`, `workspace_presentation.pinned`) ->
//! the sidebar document: a set flag is the document's Pin, a cleared one its
//! Unpin (`sidebar_doc_sync` marks a changed flag dirty and calls this).

use rusqlite::{Connection, OptionalExtension};

use cmux_layout_reducer::sidebar_doc::reduce::Batch;
use cmux_layout_reducer::sidebar_doc::{Op, PINNED_SECTION_ID, WorkspaceRef};

use super::sidebar_doc_sync::try_apply;

pub(super) fn sync_flag(
    connection: &Connection,
    batch: &mut Batch<'_>,
    local: &str,
    key: &str,
) -> anyhow::Result<()> {
    let Some(id) = super::values::workspace_public_id_for_key(connection, key)? else {
        return Ok(());
    };
    let pinned = connection
        .query_row(
            "SELECT pinned FROM workspace_presentation WHERE workspace_key = ?1",
            [key],
            |r| r.get::<_, i64>(0),
        )
        .optional()?
        .unwrap_or(0)
        != 0;
    // A cleared flag is an unpin (`set-workspace-metadata {pinned: false}`,
    // the `workspace-pin-v1` path: the app's palette, row menu and CLI on a
    // workspace the document does not show yet, iOS without the document,
    // the flag the Mac mirrors to a workspace's own daemon). It goes
    // through the document's own Unpin, so the workspace lands at the top of
    // its machine section like every other unpin. The flag is dirty only when
    // it changed (the triggers), and its row is deleted only by an update that
    // clears it, so this is never a close. A member of a pinned group is
    // pinned with its group and stays.
    if !pinned {
        let reference = WorkspaceRef::new(local, &id);
        if let Some(item) = batch.doc().workspace_item(&reference)
            && item.section == PINNED_SECTION_ID
            && item.parent.is_none()
        {
            let id = item.id.clone();
            try_apply(batch, Op::Unpin { items: vec![id] });
        }
        return Ok(());
    }
    let reference = WorkspaceRef::new(local, &id);
    if batch.doc().workspace_item(&reference).is_none() {
        try_apply(batch, Op::Adopt { refs: vec![reference.clone()], to: None });
    }
    if let Some(item) = batch.doc().workspace_item(&reference)
        && item.section != PINNED_SECTION_ID
    {
        let id = item.id.clone();
        try_apply(batch, Op::Pin { items: vec![id] });
    }
    Ok(())
}
