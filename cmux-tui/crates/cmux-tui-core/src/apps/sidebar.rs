//! App sections enter the sidebar once; the document owns their order after that.
//! Placement and its durable receipt share the document's SQLite transaction.

use cmux_layout_reducer::sidebar_doc::Section;
use serde_json::{Value, json};

use crate::WorkspaceMutation;
use cmux_tui_apps::apps::sidebar::{
    INITIALIZED, has_receipt, placement_ops, receipt_key, write_receipt,
};

pub(super) fn place(
    mux: &crate::Mux,
    sections: &[Section],
    automatic: bool,
) -> anyhow::Result<Value> {
    if automatic {
        let unchanged = mux.read_registry_state(|connection| {
            anyhow::ensure!(
                has_receipt(connection, INITIALIZED)?,
                "sidebar placement not initialized"
            );
            let mut all_seen = true;
            for section in sections {
                if let Some(key) = receipt_key(section)
                    && !has_receipt(connection, &key)?
                {
                    all_seen = false;
                    break;
                }
            }
            if all_seen {
                crate::state::sidebar_doc_store::with_doc(connection, |doc| {
                    Ok(Some(json!({"revision": doc.revision.to_string(), "inverse": []})))
                })
            } else {
                Ok(None)
            }
        })?;
        if let Some(result) = unchanged {
            return Ok(result);
        }
    }
    mux.commit_sidebar_ops(
        &WorkspaceMutation::daemon_local("apps.sidebar.place"),
        "apps.sidebar.place",
        &json!({"sections": sections, "automatic": automatic}),
        |transaction, doc| placement_ops(transaction, doc, sections, automatic),
    )
    .map(|commit| commit.result)
}

/// Seed receipts once, before startup installs any defaults or customization.
/// Only metadata is written: an upgrade must not add, move or remove sections. So it is
/// written as metadata, not as a sidebar commit: it takes no resource revision and
/// publishes no change (a fresh daemon's first real change is revision 1).
pub(super) fn initialize(mux: &crate::Mux, existing: &[Section]) -> anyhow::Result<()> {
    if mux.read_registry_state(|connection| has_receipt(connection, INITIALIZED))? {
        return Ok(());
    }
    mux.write_registry_meta(|transaction| {
        // A migration that failed at open leaves no document: no marker, so the next
        // start initializes again and automatic placement stays off meanwhile.
        anyhow::ensure!(
            crate::state::sidebar_doc_store::is_migrated(transaction)?,
            "sidebar document unavailable: its migration did not complete"
        );
        if !has_receipt(transaction, INITIALIZED)? {
            for section in existing {
                if let Some(key) = receipt_key(section) {
                    write_receipt(transaction, &key)?;
                }
            }
            write_receipt(transaction, INITIALIZED)?;
        }
        Ok(())
    })
}
