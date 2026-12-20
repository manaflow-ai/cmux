//! Watch changes can reach the socket reader while the brain is
//! awaiting an info or catalog response. Keep the latest profile on
//! that connection only. A replacement daemon starts its own revisions.
use super::{Arc, HashMap, Mutex, SessionSummary};

/// A reader can outlive removal from the connection's session map.
/// In particular the last notification can precede the purge reply.
#[derive(Clone, Default)]
pub struct ProfileWatch {
    row: Arc<Mutex<Option<(u64, String)>>>,
}

impl ProfileWatch {
    pub(crate) fn harness(&self) -> Option<String> {
        self.row
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .as_ref()
            .map(|(_, h)| h.clone())
    }
}

#[derive(Default)]
pub(super) struct Profiles {
    rows: Mutex<HashMap<String, ProfileWatch>>,
}

impl Profiles {
    pub(super) fn observe(&self, row: &SessionSummary, listed: bool) {
        if row.harness.is_empty() {
            return;
        }
        let watch = self.watch(&row.session_id);
        let mut value = watch
            .row
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if let Some((revision, _)) = value.as_ref()
            && (row.state_seq < *revision || (listed && row.state_seq == *revision))
        {
            return;
        }
        *value = Some((row.state_seq, row.harness.clone()));
    }
    pub(super) fn watch(&self, id: &str) -> ProfileWatch {
        self.rows
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .entry(id.to_owned())
            .or_default()
            .clone()
    }
    pub(super) fn remove(&self, id: &str) {
        self.rows
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .remove(id);
    }
}
