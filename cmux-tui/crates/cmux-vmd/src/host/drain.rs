//! Drain a host for a kernel patch reboot: write every machine to disk, take nothing new.

use std::time::{Duration, Instant};

use serde_json::json;

use super::{Host, Result, ms};

impl Host {
    /// Drain for a reboot: write the drain marker ([`Self::draining`]), so every create, fork
    /// and resume is refused from now on, then write every machine still in memory to disk, so
    /// each survives the reboot and resumes on its next guest call after it. The marker stays
    /// until [`Self::undrain`] (an operator, once the rebooted host checks out). Returns what moved and what did not; `in_memory` 0 and
    /// `reserved_mib` 0 mean the host can reboot without losing a machine.
    pub async fn drain(&self, deadline: Duration) -> Result<serde_json::Value> {
        tokio::fs::write(self.drain_path(), b"").await?;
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
        match tokio::fs::remove_file(self.drain_path()).await {
            Ok(()) => {}
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
            Err(e) => return Err(e.into()),
        }
        Ok(json!({"draining": false}))
    }
}
