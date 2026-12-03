//! A frontend browser's engine moves in place (`frontend-browser-tab-engine-v1`):
//! a Chromium tab whose protected media cannot play moves to WebKit.

use super::*;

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
