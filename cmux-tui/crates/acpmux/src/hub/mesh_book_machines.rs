//! The person's other machines the hub's address book lists, by hub `daemonId`: which daemon is this
//! machine, and what a name may stand for when another machine has this one's.

use super::*;

/// The machines of `book` this person has beside this one, by hub `daemonId`, to their host. A
/// machine with no `daemonId` is left out: nothing can dial it. This machine is told by its key
/// (`own_daemon`), not its name: two machines may share a host name, and macOS takes one from the
/// network. Its name still leaves out a daemon while the key is not known yet, and one whose key
/// is of another install on this very box (`here`, from this box's own records).
pub(super) fn mine_by_key(
    book: &AddressBook,
    own_user: &str,
    own_daemon: Option<&str>,
    here: &dyn Fn(&str) -> bool,
) -> BTreeMap<String, String> {
    let key = own_daemon.filter(|key| !key.is_empty());
    book.daemons
        .iter()
        .filter(|d| !own_user.is_empty() && d.user == own_user && !d.host.is_empty())
        .filter(|d| !d.daemon_id.is_empty() && key != Some(d.daemon_id.as_str()))
        .filter(|d| {
            !crate::pairing::is_this_machine(&d.host) || (key.is_some() && !here(&d.daemon_id))
        })
        .take(MAX_BOOK_ROWS)
        .map(|d| (d.daemon_id.clone(), d.host.clone()))
        .collect()
}

impl Hub {
    /// Replace the machines the book lists by `daemonId` (`mine_by_key`). Empty when the relay
    /// stops.
    pub fn set_mesh_book_machines(&self, machines: BTreeMap<String, String>) {
        let mut book = self.mesh_book.lock().unwrap_or_else(|e| e.into_inner());
        let now = crate::store::now_ms();
        let gone: Vec<(String, String)> = book
            .machines
            .iter()
            .filter(|(key, _)| !machines.contains_key(*key))
            .map(|(k, h)| (k.clone(), h.clone()))
            .collect();
        for (key, host) in gone {
            book.dropped.insert(key, (host, now));
        }
        book.dropped.retain(|key, (_, at)| {
            !machines.contains_key(key) && now.saturating_sub(*at) < RELIST_GRACE.as_millis() as u64
        });
        while book.dropped.len() > MAX_BOOK_ROWS {
            let oldest = book.dropped.iter().min_by_key(|(_, (_, at))| *at).map(|(k, _)| k.clone());
            match oldest {
                Some(key) => book.dropped.remove(&key),
                None => break,
            };
        }
        book.machines = machines;
        // A set book is a read one: a move that resolves a name must not wait for a heartbeat.
        book.machines_read = true;
        book.machines_reads = book.machines_reads.wrapping_add(1);
        book.machines_changed.notify_waiters();
    }

    /// The host of the machine whose hub `daemonId` is `key`, when the book lists it as one of
    /// this person's other machines.
    pub(crate) fn mesh_book_machine(&self, key: &str) -> Option<String> {
        self.mesh_book.lock().unwrap_or_else(|e| e.into_inner()).machines.get(key).cloned()
    }

    /// Each of this person's other machines the book lists: `(daemonId, host)`, for a lookup by
    /// either. One with this machine's own name goes by its id only (`(daemonId, daemonId)`): its
    /// name means this machine as well, so a call or a chat by that name goes to neither.
    pub(crate) fn mesh_book_machines(&self) -> Vec<(String, String)> {
        let mut machines = self.mesh_book_listed();
        let own = crate::pairing::own_names();
        for (key, host) in &mut machines {
            if own.iter().any(|own| own.eq_ignore_ascii_case(host)) {
                host.clone_from(key);
            }
        }
        machines
    }

    /// [`Self::mesh_book_machines`], each with the host the book lists: to show, or to go by id.
    pub(crate) fn mesh_book_listed(&self) -> Vec<(String, String)> {
        let book = self.mesh_book.lock().unwrap_or_else(|e| e.into_inner());
        book.machines.iter().map(|(key, host)| (key.clone(), host.clone())).collect()
    }

    /// [`Self::mesh_book_machines`] once a hub read has filled them, waiting up to `wait` for the
    /// first read after this daemon starts; `None` when none came in time. A `session move` run
    /// 3 s after a restart found the list still empty and called its target unlisted
    /// (session-move-gcp, 2026-11-27 00:52Z).
    pub(crate) async fn mesh_book_machines_once_read(
        &self,
        wait: std::time::Duration,
    ) -> Option<Vec<(String, String)>> {
        let deadline = tokio::time::Instant::now() + wait;
        loop {
            let changed = {
                let book = self.mesh_book.lock().unwrap_or_else(|e| e.into_inner());
                (!book.machines_read).then(|| book.machines_changed.clone())
            };
            let Some(changed) = changed else { return Some(self.mesh_book_machines()) };
            let notified = changed.notified();
            tokio::pin!(notified);
            notified.as_mut().enable();
            // A read between the check and `enable` would be missed: look once more.
            if self.mesh_book.lock().unwrap_or_else(|e| e.into_inner()).machines_read {
                continue;
            }
            if tokio::time::timeout_at(deadline, notified).await.is_err() {
                return None;
            }
        }
    }

    /// The machines of [`Self::mesh_book_machines`] no ssh peer of this daemon already names:
    /// the app's workspace targets (`_acpmux/machine_routes`), where an ssh peer's machine is
    /// listed by its ssh row, not twice.
    pub(crate) fn mesh_book_route_machines(&self) -> Vec<(String, String)> {
        let ssh: std::collections::HashSet<String> = self.peers.load().keys().cloned().collect();
        let mut machines = self.mesh_book_listed();
        machines.retain(|(_, host)| !ssh.contains(host));
        machines
    }
}
