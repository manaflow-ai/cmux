//! Frontend browser tabs of a deleted browser profile (cx-d0d.89): the
//! delete moves them to the default profile in its own transaction, so no
//! record names a profile that no longer exists, whichever client deleted it.
//! And a frontend browser's engine move in place
//! (`frontend-browser-tab-engine-v1`): a Chromium tab whose protected media
//! cannot play moves to WebKit.

use super::*;

// A sibling of this module (`presentation_store.rs` is past its line budget).
#[path = "frontend_browser_adopt.rs"]
mod frontend_browser_adopt;

/// Clears `profile_id` from every frontend browser tab that names it, each
/// with its `browser.frontend.updated` fact, and returns their browser ids.
pub(crate) fn clear_frontend_browser_profile(
    transaction: &Transaction<'_>,
    profile_id: &str,
) -> anyhow::Result<Vec<String>> {
    let browser_ids = transaction
        .prepare(
            "SELECT browser_id FROM frontend_browser_tabs WHERE profile_id = ?1
             ORDER BY browser_id ASC",
        )?
        .query_map([profile_id], |row| row.get::<_, String>(0))?
        .collect::<Result<Vec<_>, _>>()?;
    transaction.execute(
        "UPDATE frontend_browser_tabs SET profile_id = NULL WHERE profile_id = ?1",
        [profile_id],
    )?;
    for browser_id in &browser_ids {
        let record = read_frontend_browser(transaction, browser_id)?;
        append_presentation_record(
            transaction,
            "browser.frontend.updated",
            vec![browser_subject(browser_id)],
            &json!({"browser_id": browser_id, "browser": record}),
        )?;
    }
    Ok(browser_ids)
}

impl WorkspaceRegistry {
    /// Move a frontend browser to another engine (`webkit` or `cef`) in
    /// place (`frontend-browser-tab-engine-v1`): the record keeps its id,
    /// URL and profile; the app that hosts it re-makes the page on the new
    /// engine. Returns the record and whether it changed.
    pub fn set_frontend_browser_engine(
        &mut self,
        browser_id: &str,
        engine: &str,
    ) -> anyhow::Result<(FrontendBrowserRecord, bool)> {
        validate_browser_public_id(browser_id)?;
        let db = self.connection.get();
        let tx = db.unchecked_transaction()?;
        let before = read_frontend_browser(&tx, browser_id)?
            .ok_or_else(|| anyhow::anyhow!("browser {browser_id} is not frontend-rendered"))?;
        let mut record = before.clone();
        record.engine = engine.to_string();
        record.validate()?;
        if record == before {
            tx.commit()?;
            return Ok((record, false));
        }
        tx.execute(
            "UPDATE frontend_browser_tabs SET engine = ?2 WHERE browser_id = ?1",
            params![browser_id, record.engine],
        )?;
        append_presentation_record(
            &tx,
            "browser.frontend.updated",
            vec![browser_subject(browser_id)],
            &json!({"browser_id": browser_id, "browser": record}),
        )?;
        tx.commit()?;
        Ok((record, true))
    }
}
