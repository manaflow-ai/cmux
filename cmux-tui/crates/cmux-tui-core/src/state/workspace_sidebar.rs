//! The workspace API's sidebar projection and pin operations share the palette's document.

use std::collections::HashMap;

use cmux_layout_reducer::sidebar_doc::{
    Body, Doc, Op, PINNED_SECTION_ID, WorkspaceRef, workspace_item_id,
};
use rusqlite::Connection;
use serde_json::{Value, json};

use super::{sidebar_doc_store as store, sidebar_doc_sync, values::local_registry_id};

pub(crate) fn pin_ops(doc: &Doc, local: &str, workspace: &str, pinned: bool) -> Vec<Op> {
    let reference = WorkspaceRef::new(local, workspace);
    let mut ops = Vec::new();
    let id = match doc.workspace_item(&reference) {
        Some(item) => item.id.clone(),
        None if !pinned => return ops,
        None => {
            let id = workspace_item_id(&reference);
            ops.push(Op::Adopt { refs: vec![reference], to: None });
            id
        }
    };
    ops.push(if pinned { Op::Pin { items: vec![id] } } else { Op::Unpin { items: vec![id] } });
    ops
}

pub(crate) fn decorate(connection: &Connection, workspaces: &mut [Value]) -> anyhow::Result<()> {
    if workspaces.is_empty() {
        return Ok(());
    }
    let ids = serde_json::to_string(
        &workspaces.iter().filter_map(|row| row["id"].as_str()).collect::<Vec<_>>(),
    )?;
    let local = local_registry_id(connection)?;
    let mut statement = connection.prepare_cached(
        "SELECT rw.public_id,
                CASE WHEN pw.workspace_key IS NOT NULL THEN pw.group_id ELSE p.group_id END,
                CASE WHEN pw.workspace_key IS NOT NULL THEN pg.name ELSE wg.name END
         FROM json_each(?1) AS entry
         CROSS JOIN resource_workspaces AS rw ON rw.public_id = entry.value
         LEFT JOIN workspace_presentation AS p ON p.workspace_key = rw.workspace_key
         LEFT JOIN workspace_groups AS wg ON wg.group_id = p.group_id
         LEFT JOIN personal_workspaces AS pw ON pw.workspace_key = rw.workspace_key AND pw.session_id = ?2
         LEFT JOIN personal_groups AS pg ON pg.group_id = pw.group_id"
    )?;
    let groups = statement
        .query_map(rusqlite::params![ids, local], |row| {
            Ok((
                row.get::<_, String>(0)?,
                (row.get::<_, Option<String>>(1)?, row.get::<_, Option<String>>(2)?),
            ))
        })?
        .collect::<Result<HashMap<_, _>, _>>()?;
    for row in workspaces.iter_mut() {
        let group = row["id"].as_str().and_then(|id| groups.get(id));
        let (id, name) = group.cloned().unwrap_or_default();
        let pinned = row["extra"]["pinned"].as_bool().unwrap_or(false);
        let position = row["index"].clone();
        if let Some(fields) = row.as_object_mut() {
            fields.insert("pinned".into(), json!(pinned));
            fields.insert("group_id".into(), json!(id));
            fields.insert("group_name".into(), json!(name));
            fields.insert("sidebar_position".into(), position);
        }
    }
    if !store::is_migrated(connection)? {
        return Ok(());
    }
    store::with_doc(connection, |doc| {
        let order = super::sidebar_doc_order::order_in(doc, &local);
        let ranks: HashMap<_, _> =
            order.ids().iter().enumerate().map(|(i, id)| (id.as_str(), i)).collect();
        for row in workspaces {
            let Some(id) = row["id"].as_str() else { continue };
            let Some(item) = doc.workspace_item(&WorkspaceRef::new(&local, id)) else { continue };
            let position = ranks.get(id).copied();
            let group = item.parent.as_deref().and_then(|id| doc.item(id));
            let (group_id, group_name) = match group {
                Some(group) => match &group.body {
                    Body::Group { name, .. } => {
                        (Some(sidebar_doc_sync::legacy_group_id(&group.id)), Some(name.clone()))
                    }
                    _ => (None, None),
                },
                None => (None, None),
            };
            let pinned = (item.section == PINNED_SECTION_ID && item.parent.is_none())
                || item.pinned_in_group();
            if let Some(fields) = row.as_object_mut() {
                fields.insert("pinned".into(), json!(pinned));
                fields.insert("group_id".into(), json!(group_id));
                fields.insert("group_name".into(), json!(group_name));
                fields.insert("sidebar_position".into(), json!(position));
            }
        }
        Ok(())
    })
}
