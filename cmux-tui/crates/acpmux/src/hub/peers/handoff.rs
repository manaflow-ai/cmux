//! A restart closes the SSH tunnel even when the handshake is still running. The new
//! daemon normally postpones saved peers until used. Pass only unfinished dials across
//! this boundary, never credentials, routes, or the list of normally idle machines.
use super::Hub;
use crate::store::now_ms;
use std::collections::HashSet;
use std::path::Path;

const FILE: &str = "pending-peer-dials.json";

impl Hub {
    pub(crate) fn note_pending_dials(&self, home: &Path) {
        let names: Vec<_> = self
            .peers
            .load()
            .values()
            .filter(|p| !p.leased && !p.idle_parked() && !p.ready())
            .filter(|p| p.handshaking() || p.is_wanted() || p.has_refreshed_peer_token())
            .map(|p| p.name.clone())
            .collect();
        let path = home.join(FILE);
        if names.is_empty() {
            let _ = crate::home_fs::remove_file(&path);
        } else if let Ok(body) = serde_json::to_vec(&(now_ms(), names)) {
            let _ = crate::home_fs::write_json_private(&path, &body);
        }
    }
}

pub(super) fn take(home: &Path) -> HashSet<String> {
    let path = home.join(FILE);
    let Ok(file) = crate::home_fs::OpenOptions::new().read(true).open(&path) else {
        return HashSet::new();
    };
    let _ = crate::home_fs::remove_file(&path);
    serde_json::from_reader::<_, (u64, HashSet<String>)>(std::io::BufReader::new(file))
        .ok()
        .filter(|(at, _)| now_ms().checked_sub(*at).is_some_and(|age| age < 60_000))
        .map(|(_, names)| names)
        .unwrap_or_default()
}
