//! Watch changes can reach the socket reader while the brain is
//! awaiting an info or catalog response. Keep the latest profile on
//! that connection only. A replacement daemon starts its own revisions.
use super::{HashMap, Mutex, SessionSummary};

#[derive(Default)]
pub(super) struct Profiles {
    rows: Mutex<HashMap<String, (u64, String)>>,
}

impl Profiles {
    pub(super) fn observe(&self, row: &SessionSummary, listed: bool) {
        if row.harness.is_empty() {
            return;
        }
        let mut rows = self
            .rows
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if let Some((revision, _)) = rows.get(&row.session_id)
            && (row.state_seq < *revision || (listed && row.state_seq == *revision))
        {
            return;
        }
        rows.insert(row.session_id.clone(), (row.state_seq, row.harness.clone()));
    }
    pub(super) fn get(&self, id: &str) -> Option<String> {
        self.rows
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .get(id)
            .map(|(_, h)| h.clone())
    }
    pub(super) fn remove(&self, id: &str) {
        self.rows
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .remove(id);
    }
}
