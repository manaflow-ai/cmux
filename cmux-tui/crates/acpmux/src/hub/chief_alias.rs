//! Part of `Hub`; see `hub/mod.rs`. The live Chief a turn pipe name stands for
//! (`chief_alias.rs`), read from this daemon's own sessions.

use super::*;

impl Hub {
    /// The summary rows `chief_alias` reads, for this daemon's own sessions.
    fn chief_rows(&self) -> Vec<Value> {
        self.session_handles()
            .iter()
            .map(|s| {
                let m = s.meta();
                json!({
                    "sessionId": s.id,
                    "name": m.name,
                    "harness": m.harness,
                    "family": m.family,
                    "cwd": m.cwd.to_string_lossy(),
                    "status": serde_json::to_value(&m.status).unwrap_or_default(),
                })
            })
            .collect()
    }

    /// The live Chief a turn pipe `name` (with its folder `cwd`, when it still has one) belongs
    /// to: `None` for a name that is no Chief pipe or when no Chief is live here.
    pub fn chief_for_turn(
        &self,
        name: &str,
        cwd: Option<&std::path::Path>,
    ) -> Option<Arc<Session>> {
        if !crate::chief_alias::is_turn_name(name) {
            return None;
        }
        let rows = self.chief_rows();
        let cwd = cwd.map(|c| c.to_string_lossy().into_owned());
        let id =
            crate::chief_alias::owner_row(&rows, cwd.as_deref())?["sessionId"].as_str()?.to_owned();
        self.session_handles().into_iter().find(|s| s.id == id)
    }

    /// The live local Chief a name (`Chief`, a former or deleted `optchat-<home>-<n>`) stands for,
    /// when no session has that name.
    pub(crate) fn chief_alias_of(&self, key: &str) -> Option<Arc<Session>> {
        if crate::chief_alias::is_turn_name(key) {
            return self.chief_for_turn(key, None);
        }
        if crate::chief_alias::is_chief_query(key) {
            let rows = self.chief_rows();
            let lower = key.trim().to_ascii_lowercase();
            let rows: Vec<Value> = rows
                .into_iter()
                .filter(|r| r["name"].as_str().is_some_and(|n| n.eq_ignore_ascii_case(&lower)))
                .collect();
            let id =
                crate::chief_alias::prefer_live_local(rows.iter().collect()).first()?["sessionId"]
                    .as_str()?
                    .to_owned();
            return self.session_handles().into_iter().find(|s| s.id == id);
        }
        None
    }
}
