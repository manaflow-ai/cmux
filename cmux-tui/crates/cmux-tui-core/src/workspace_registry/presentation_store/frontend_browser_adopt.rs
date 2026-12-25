//! A browser the daemon made that a frontend takes over (`Mux::host_unhosted_browser_in_frontend`):
//! the browser already exists (its `resource_browsers` row, its tab), so the record is
//! registered under its id without `put_frontend_browser`'s check for a new id. The same
//! `browser.frontend.registered` fact as a new frontend browser, so a replay and every reader
//! see one kind of record.

use super::super::*;

impl WorkspaceRegistry {
    /// Register `record` for the existing browser `browser_id`. False, writing nothing, when the
    /// browser already has a frontend record.
    pub fn adopt_frontend_browser(
        &mut self,
        browser_id: &str,
        record: &FrontendBrowserRecord,
    ) -> anyhow::Result<bool> {
        validate_browser_public_id(browser_id)?;
        record.validate()?;
        let db = self.connection.get();
        let tx = db.unchecked_transaction()?;
        if read_frontend_browser(&tx, browser_id)?.is_some() {
            tx.commit()?;
            return Ok(false);
        }
        tx.execute(
            "INSERT INTO frontend_browser_tabs(
               browser_id, engine, url, title, favicon_url, profile_id, owner
             ) VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7)",
            params![
                browser_id,
                record.engine,
                record.url,
                record.title,
                record.favicon_url,
                record.profile_id,
                record.owner
            ],
        )?;
        append_presentation_record(
            &tx,
            "browser.frontend.registered",
            vec![browser_subject(browser_id)],
            &json!({"browser_id": browser_id, "browser": record}),
        )?;
        tx.commit()?;
        Ok(true)
    }
}
