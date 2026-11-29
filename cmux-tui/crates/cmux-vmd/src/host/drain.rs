//! Drain a host for a kernel patch reboot: write every machine to disk, take nothing new.

use std::path::Path;
use std::time::{Duration, Instant};

use serde_json::json;

use super::{Host, Result, ms};

/// The drain marker under the root: holds the boot id of the boot that drained.
pub(super) const DRAIN_MARKER: &str = "draining";

fn boot_id() -> Option<String> {
    std::fs::read_to_string("/proc/sys/kernel/random/boot_id").ok().map(|s| s.trim().to_owned())
}

/// Whether a drain left at `marker` still holds: written in this boot (the daemon restarted
/// before the reboot). One from an earlier boot is over (the host rebooted), and is removed.
pub(super) fn drain_survives_restart(marker: &Path) -> bool {
    drain_holds(std::fs::read_to_string(marker).ok().as_deref(), boot_id().as_deref(), || {
        let _ = std::fs::remove_file(marker);
    })
}

fn drain_holds(marker: Option<&str>, boot: Option<&str>, clear: impl FnOnce()) -> bool {
    let Some(drained_in) = marker else { return false };
    if boot.is_some_and(|b| b == drained_in.trim()) {
        return true;
    }
    clear();
    false
}

impl Host {
    /// Drain for a reboot: refuse every create, fork and resume from disk from now on, then
    /// write every machine still in memory to disk, so each survives the reboot and resumes on
    /// its next guest call after it. The drain is kept in `<root>/draining` with this boot's id,
    /// so a daemon restarted before the reboot stays drained and the first start after one
    /// undrains on its own. Returns what moved and what did not; `in_memory` 0 and
    /// `reserved_mib` 0 mean the host can reboot without losing a machine.
    pub async fn drain(&self, deadline: Duration) -> Result<serde_json::Value> {
        self.lock_state().draining = true;
        tokio::fs::write(self.cfg.root.join(DRAIN_MARKER), boot_id().unwrap_or_default()).await?;
        let t = Instant::now();
        let mut written = Vec::new();
        let mut failed = serde_json::Map::new();
        loop {
            let (todo, reserved) = {
                let st = self.lock_state();
                let ids: Vec<String> = st
                    .machines
                    .values()
                    .filter(|m| !m.on_disk && !failed.contains_key(&m.id))
                    .map(|m| m.id.clone())
                    .collect();
                (ids, st.reserved_mib)
            };
            // A create or fork that reserved before the drain is still on its way up: its
            // machine shows up once it is made, so wait for it and write it out too.
            if todo.is_empty() && (reserved == 0 || t.elapsed() >= deadline) {
                break;
            }
            if t.elapsed() >= deadline {
                for id in todo {
                    failed.insert(id, json!("drain deadline passed"));
                }
                break;
            }
            if todo.is_empty() {
                tokio::time::sleep(Duration::from_millis(200)).await;
                continue;
            }
            for id in todo {
                let lock = self.machine_lock(&id);
                let _g = lock.lock().await;
                let Ok(m) = self.machine(&id) else { continue };
                if m.on_disk {
                    continue;
                }
                match self.write_out(&id, &m).await {
                    Ok(_) => written.push(id),
                    Err(e) => {
                        failed.insert(id, json!(e.to_string()));
                    }
                }
            }
        }
        let st = self.lock_state();
        let in_memory = st.machines.values().filter(|m| !m.on_disk).count();
        Ok(json!({
            "draining": true,
            "written_to_disk": written,
            "failed": failed,
            "in_memory": in_memory,
            "reserved_mib": st.reserved_mib,
            "on_disk": st.machines.values().filter(|m| m.on_disk).count(),
            "drain_ms": ms(t),
        }))
    }

    /// Take creates, forks and resumes again ([`Self::drain`] undone).
    pub async fn undrain(&self) -> Result<serde_json::Value> {
        self.lock_state().draining = false;
        match tokio::fs::remove_file(self.cfg.root.join(DRAIN_MARKER)).await {
            Ok(()) => {}
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
            Err(e) => return Err(e.into()),
        }
        Ok(json!({"draining": false}))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_drain_holds_only_within_the_boot_that_made_it() {
        let mut cleared = false;
        assert!(drain_holds(Some("boot-a\n"), Some("boot-a"), || cleared = true));
        assert!(!cleared, "same boot: the daemon restarted mid-drain, so it stays drained");
        assert!(!drain_holds(Some("boot-a"), Some("boot-b"), || cleared = true));
        assert!(cleared, "a reboot ends the drain and removes its marker");
        assert!(!drain_holds(None, Some("boot-b"), || panic!("no marker, nothing to clear")));
        let mut cleared = false;
        assert!(!drain_holds(Some(""), None, || cleared = true));
        assert!(cleared, "no boot id to compare: fail open, undrained");
    }
}
