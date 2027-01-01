//! The presentation snapshot reader (moved out of presentation_store.rs).

use super::*;

#[cfg(test)]
thread_local! {
    static PRESENTATION_READS: std::cell::Cell<u64> = const { std::cell::Cell::new(0) };
}

impl WorkspaceRegistry {
    /// Whole presentation reads on this thread (test hook).
    #[cfg(test)]
    pub(crate) fn presentation_reads_for_test() -> u64 {
        PRESENTATION_READS.with(std::cell::Cell::get)
    }

    /// Groups in order plus the presentation of every live workspace.
    pub fn presentation_snapshot(&self) -> anyhow::Result<PresentationSnapshot> {
        #[cfg(test)]
        PRESENTATION_READS.with(|reads| reads.set(reads.get() + 1));
        let groups = read_groups(&self.connection.get())?;
        let db = self.connection.get();
        let mut statement = db.prepare(
            "SELECT p.workspace_key, p.group_id, p.color, p.icon, p.title, p.pinned,
                    p.marked_unread, p.description, p.task_status, p.keep_awake
             FROM workspace_presentation AS p
             JOIN workspaces AS w ON w.workspace_key = p.workspace_key
             WHERE w.tombstoned = 0",
        )?;
        let rows = statement.query_map([], |row| {
            Ok((
                row.get::<_, String>(0)?,
                WorkspacePresentationRecord {
                    group: row.get(1)?,
                    color: row.get(2)?,
                    icon: row.get(3)?,
                    title: row.get(4)?,
                    pinned: row.get::<_, i64>(5)? != 0,
                    marked_unread: row.get::<_, i64>(6)? != 0,
                    description: row.get(7)?,
                    task_status: row.get(8)?,
                    keep_awake: row.get::<_, i64>(9)? != 0,
                },
            ))
        })?;
        let mut workspaces = HashMap::new();
        for row in rows {
            let (key, mut record) = row?;
            if record.group.as_deref().is_some_and(|id| !groups.iter().any(|g| g.id == id)) {
                record.group = None;
            }
            if !record.is_empty() {
                workspaces.insert(key, record);
            }
        }
        let db = self.connection.get();
        let pins = db
            .prepare(
                "SELECT p.tab_id, p.url FROM tab_presentation AS p
                 JOIN resource_tabs AS t ON t.public_id = p.tab_id
                 WHERE p.pinned = 1 AND t.deleted_revision IS NULL",
            )?
            .query_map([], |row| Ok((row.get::<_, String>(0)?, row.get::<_, Option<String>>(1)?)))?
            .collect::<Result<Vec<_>, _>>()?;
        let pinned_urls = pins
            .iter()
            .filter_map(|(tab, url)| url.clone().map(|url| (tab.clone(), url)))
            .collect::<HashMap<_, _>>();
        let pinned_tabs = pins.into_iter().map(|(tab, _)| tab).collect::<HashSet<_>>();
        let mut frontend_browsers = HashMap::new();
        {
            let db = self.connection.get();
            let mut statement = db.prepare(
                "SELECT f.browser_id, f.engine, f.url, f.title, f.favicon_url, f.profile_id, f.owner
                 FROM frontend_browser_tabs AS f
                 WHERE NOT EXISTS (
                   SELECT 1 FROM resource_browsers AS b
                   WHERE b.public_id = f.browser_id AND b.lifecycle = 'tombstoned'
                 )",
            )?;
            let rows = statement.query_map([], |row| {
                Ok((
                    row.get::<_, String>(0)?,
                    FrontendBrowserRecord {
                        engine: row.get(1)?,
                        url: row.get(2)?,
                        title: row.get(3)?,
                        favicon_url: row.get(4)?,
                        profile_id: row.get(5)?,
                        owner: row.get(6)?,
                    },
                ))
            })?;
            for row in rows {
                let (browser_id, record) = row?;
                frontend_browsers.insert(browser_id, record);
            }
        }
        let tab_groups = read_tab_group_state(&self.connection.get())?;
        let saved_tab_groups = read_saved_tab_groups(&self.connection.get())?;
        let screens = super::super::screen_store::read_screen_state(&self.connection.get())?;
        let saved_screen_groups =
            super::super::screen_store::read_saved_screen_groups(&self.connection.get())?;
        let kept_tabs = crate::state::kept_tab_store::read_kept_tabs(&self.connection.get())?;
        let tab_attention =
            crate::state::tab_state_store::read_tab_attention(&self.connection.get())?;
        let conversation_tabs = read_conversation_tabs(&self.connection.get())?;
        let remote_terminals = read_remote_terminals(&self.connection.get())?;
        let home_workspace =
            crate::state::home_store::live_home(&self.connection.get())?.map(|h| h.1);
        let app_workspaces = crate::state::home_store::live_app_workspaces(&self.connection.get())?;
        let dock_workspaces =
            crate::state::home_store::live_dock_workspaces(&self.connection.get())?;
        let app_tabs = crate::state::app_workspaces::read_app_tabs(&self.connection.get())?;
        let recovered_terminals = read_recovered_terminals(&self.connection.get())?;
        Ok(PresentationSnapshot {
            groups,
            workspaces,
            pinned_tabs,
            pinned_urls,
            frontend_browsers,
            conversation_tabs,
            remote_terminals,
            home_workspace,
            app_workspaces,
            dock_workspaces,
            recovered_terminals,
            app_tabs,
            tab_groups,
            saved_tab_groups,
            screens,
            saved_screen_groups,
            kept_tabs,
            tab_attention,
        })
    }
}

/// The live terminals recovered from orphaned hosts (`workspace-recovered-v1`): rows whose launch
/// spec is the recovered one (`mux/orphan_hosts.rs`), not tombstoned or deleted.
fn read_recovered_terminals(connection: &Connection) -> anyhow::Result<HashSet<String>> {
    let mut statement = connection.prepare(
        "SELECT terminal_id FROM terminal_hosts
         WHERE deleted_revision IS NULL AND lifecycle != 'tombstoned'
           AND json_extract(launch_spec_json, '$.recovered_terminal') = 1",
    )?;
    let rows = statement.query_map([], |row| row.get::<_, String>(0))?;
    Ok(rows.collect::<Result<_, _>>()?)
}
