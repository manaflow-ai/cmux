//! Which old writes move a group's item in the sidebar document
//! ([`super::sidebar_doc_sync`], old -> document).
//!
//! Every old write of a group row leaves a `group` mark, by one trigger for
//! its name, color, icon, fold, room, pin, slot and place in the group order.
//! Following that mark used to put the group's item where the old order has
//! the group, whatever the write changed. The document may have placed the
//! group elsewhere since (a row made above it, a drag), so a fold from the
//! command line moved the group, and a group create or a group move, which
//! renumbers every group, moved them all.
//!
//! A `slot` mark beside the `group` mark says the write named the group's
//! place: the row was inserted, or its slot (`top_position`) or its pin
//! changed (two triggers of their own), or it was the group moved in the
//! group order ([`write_moved_order`]: only the moved one changed its place).
//! The old order places a group that has a `slot` mark; any other marked
//! group takes the changed fields and keeps its place.
//!
//! The older trigger is left as it is, and no table or column is added: a
//! binary from before this file follows the same store as it did. It reads
//! the `group` marks, never a `slot` mark, and clears both.

use std::collections::HashSet;

use rusqlite::{OptionalExtension, Transaction};

use crate::workspace_registry::personal_store::write_order;

/// The slot triggers. Run at every open, after the dirty table exists;
/// additive.
pub(super) fn create_triggers(transaction: &Transaction<'_>) -> anyhow::Result<()> {
    let made = transaction
        .query_row(
            "SELECT 1 FROM sqlite_master
             WHERE type = 'trigger' AND name = 'sidebar_doc_group_slot_update'",
            [],
            |_| Ok(()),
        )
        .optional()?
        .is_some();
    transaction.execute_batch(
        "CREATE TRIGGER IF NOT EXISTS sidebar_doc_group_slot_insert AFTER INSERT ON personal_groups
         BEGIN INSERT OR IGNORE INTO sidebar_doc_dirty(kind, a) VALUES('slot', NEW.group_id); END;
         CREATE TRIGGER IF NOT EXISTS sidebar_doc_group_slot_update
           AFTER UPDATE OF top_position, pinned ON personal_groups
           WHEN OLD.top_position IS NOT NEW.top_position OR OLD.pinned IS NOT NEW.pinned
         BEGIN INSERT OR IGNORE INTO sidebar_doc_dirty(kind, a) VALUES('slot', NEW.group_id); END;",
    )?;
    if !made {
        // Once, when the triggers are made: a group marked before them (a
        // write by a binary that had none) may have had its slot written.
        transaction.execute(
            "INSERT OR IGNORE INTO sidebar_doc_dirty(kind, a)
             SELECT 'slot', a FROM sidebar_doc_dirty WHERE kind = 'group'",
            [],
        )?;
    }
    Ok(())
}

/// Write the old group order `order` after `moved` was moved in it, and mark
/// that group's place. The order write is no slot write by the triggers: it
/// renumbers every group, and only the moved one changed its place.
pub(crate) fn write_moved_order(
    transaction: &Transaction<'_>,
    order: &[String],
    moved: &str,
) -> anyhow::Result<()> {
    write_order(transaction, "personal_groups", "group_id", order)?;
    mark_slot(transaction, moved)
}

/// Mark the place of `group` as named by a write.
pub(super) fn mark_slot(transaction: &Transaction<'_>, group: &str) -> anyhow::Result<()> {
    if super::sidebar_doc_sync::dirty_table(transaction)? {
        transaction.execute(
            "INSERT OR IGNORE INTO sidebar_doc_dirty(kind, a) VALUES('slot', ?1)",
            [group],
        )?;
    }
    Ok(())
}

/// The marked groups of `dirty` (rows of kind, a, b), in mark order, each
/// with whether the old order places it.
pub(super) fn marked(dirty: &[(String, String, String)]) -> Vec<(&str, bool)> {
    let of = |wanted: &'static str| {
        dirty.iter().filter(move |(kind, ..)| kind == wanted).map(|(_, a, _)| a.as_str())
    };
    let slotted: HashSet<&str> = of("slot").collect();
    let mut groups: Vec<&str> = of("group").collect();
    for group in of("slot") {
        if !groups.contains(&group) {
            groups.push(group);
        }
    }
    groups.into_iter().map(|group| (group, slotted.contains(group))).collect()
}
