//! A work machine that died or stopped answering: watch it during a guest call, say why it was
//! lost, and give its agent a new one in its place.

use std::path::Path;
use std::sync::Arc;
use std::time::{Duration, Instant};

use crate::health::{Lost, LostReason, Symptom};
use crate::proto::GuestHealth;
use crate::{cmd, vsock};

use super::{
    BROKEN_CALL_GRACE, CreateRequest, Host, MachineMeta, Result, RunState, VmdError, now_ms, tail,
    write_json,
};

impl Host {
    /// Watch a machine while a guest call runs; returns only when it is lost: its Firecracker is
    /// gone, or its guest agent missed `watchdog_strikes` pings in a row. The guest agent answers
    /// pings on their own connection and is shielded from the OOM killer, so a guest busy with a
    /// heavy command still answers. A paused machine (an explicit pause mid-call) is not counted.
    pub(super) async fn watch(&self, id: &str, dir: &Path) -> (Symptom, Option<GuestHealth>) {
        let (mut last, mut misses) = (None, 0u32);
        loop {
            tokio::time::sleep(self.cfg.watchdog_interval).await;
            if self.machine(id).map_or(true, |m| m.state != RunState::Running) {
                misses = 0;
                continue;
            }
            if cmd::firecracker_pid(&self.api_sock(dir)).await.is_none() {
                return (Symptom::ProcessGone, last);
            }
            match vsock::ping(&self.vsock_path(dir), self.cfg.watchdog_ping_timeout).await {
                Ok(h) => {
                    misses = 0;
                    last = h.or(last);
                }
                Err(_) => {
                    misses += 1;
                    if misses >= self.cfg.watchdog_strikes {
                        return (Symptom::Unresponsive, last);
                    }
                }
            }
        }
    }

    /// A guest call whose connection broke (an early EOF, a reset): when the VM itself ended (an
    /// OOM, a crash), its connection usually breaks a moment before its Firecracker is gone. Give
    /// the VM `BROKEN_CALL_GRACE` to finish dying so the caller hears why (`work_machine_lost`
    /// with its reason) instead of a bare backend error; a VM still up after that is a real
    /// backend error.
    pub(super) async fn broken_call(&self, id: &str, dir: &Path, err: anyhow::Error) -> VmdError {
        let start = Instant::now();
        loop {
            if let Some(lost) = self.machine(id).ok().and_then(|m| m.lost) {
                return VmdError::WorkMachineLost(Box::new(lost));
            }
            if cmd::firecracker_pid(&self.api_sock(dir)).await.is_none() {
                return self.mark_lost(id, Symptom::ProcessGone, None).await;
            }
            if start.elapsed() >= BROKEN_CALL_GRACE {
                return VmdError::Backend(err);
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    }

    /// Record `id` as lost, write it through and return the error that tells the caller why.
    pub(super) async fn mark_lost(
        &self,
        id: &str,
        symptom: Symptom,
        last: Option<GuestHealth>,
    ) -> VmdError {
        let dir = self.machine_dir(id);
        let console = tail(&dir.join("console.log"), 16 * 1024);
        let lost = Lost::new(id, symptom, &console, last, now_ms());
        eprintln!("cmux-vmd: machine {id} lost ({}): {}", lost.reason.as_str(), lost.message);
        let meta = {
            let mut st = self.lock_state();
            st.machines.get_mut(id).map(|m| {
                m.lost = Some(lost.clone());
                m.clone()
            })
        };
        if let Some(meta) = meta {
            let _ = write_json(&self.meta_path(id), &meta).await;
        }
        VmdError::WorkMachineLost(Box::new(lost))
    }

    /// A new machine in place of `id` (lost or not): the same image, size, labels and egress, or a
    /// fork of the same snapshot; twice the memory (up to the host budget) when it ran out. The
    /// old machine is deleted first so its memory counts toward the new one. Returns the new
    /// machine, why the old one was lost (if it was) and the create timing.
    pub async fn replace(
        self: &Arc<Self>,
        id: &str,
    ) -> Result<(MachineMeta, Option<Lost>, serde_json::Value)> {
        let old = self.machine(id)?;
        let oom = old.lost.as_ref().is_some_and(|l| l.reason == LostReason::Oom);
        let cap = u32::try_from(self.cfg.max_mem_mib).unwrap_or(u32::MAX).max(old.mem_mib);
        let mem_mib = if oom { old.mem_mib.saturating_mul(2).min(cap) } else { old.mem_mib };
        let req = CreateRequest {
            name: old.name.clone(),
            image: Some(old.image.clone()),
            vcpus: Some(old.vcpus),
            mem_mib: Some(mem_mib),
            labels: old.labels.clone(),
            egress: Some(old.egress.clone()),
        };
        let snapshot =
            old.from_snapshot.clone().filter(|s| !oom && self.snapshot_meta(s).is_some());
        self.delete(id).await?;
        let (meta, timing) = match snapshot {
            Some(sid) => self.fork(&sid, req).await?,
            None => self.create_cold(req).await?,
        };
        Ok((meta, old.lost, timing))
    }
}
