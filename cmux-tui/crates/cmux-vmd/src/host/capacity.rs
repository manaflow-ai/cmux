//! The own-host contract's capacity view, and the drain marker that empties it. The drain marker: while `<root>/draining` exists the host starts nothing (create, fork and
//! resume answer host_full) and reports no room, so placement moves on and an operator (hq
//! tools/fleet-reconcilers/vmd_kernel_drain.py) can write every machine to disk and reboot.

use std::path::PathBuf;

use serde_json::json;

use super::{Host, MachineMeta, Result, RunState, VmdError, resident_mib};

/// The own-host contract's `GET /v1/capacity` (cmux-platform `ownhost/API.md`), from a host's
/// machines and budget. `mem_mib_free` counts memory a create can get: unspent budget, plus
/// machines paused in memory when a full host writes them out (`evict_paused`). `vcpus_free` is
/// host threads less running machines' vCPUs (paused machines use none). `max_vms` is how many
/// machines this host could hold now: the ones it has plus default-size ones in `mem_mib_free`,
/// capped by its network slots.
pub(super) fn contract_capacity<'a>(
    machines: impl IntoIterator<Item = &'a MachineMeta> + Clone,
    budget_mib: u64,
    reserved_mib: u64,
    evict_paused: bool,
    host_vcpus: u64,
    default_mem_mib: u32,
    slots: u64,
) -> serde_json::Value {
    let resident = resident_mib(machines.clone());
    let evictable: u64 = if evict_paused {
        machines
            .clone()
            .into_iter()
            .filter(|m| m.state == RunState::Paused && !m.on_disk)
            .map(|m| u64::from(m.mem_mib))
            .sum()
    } else {
        0
    };
    let mem_free = budget_mib.saturating_sub(resident + reserved_mib) + evictable;
    let running_vcpus: u64 = machines
        .clone()
        .into_iter()
        .filter(|m| m.state == RunState::Running)
        .map(|m| u64::from(m.vcpus))
        .sum();
    let vms = machines.into_iter().count() as u64;
    let fit = mem_free.saturating_sub(evictable) / u64::from(default_mem_mib.max(1));
    json!({
        "vcpus_free": host_vcpus.saturating_sub(running_vcpus),
        "mem_mib_free": mem_free,
        "vms": vms,
        "max_vms": (vms + fit).min(slots),
    })
}

/// The drain marker's name under the daemon's root ([`Host::draining`]).
pub const DRAIN_FILE: &str = "draining";

/// A draining host's contract capacity: no room for another machine.
fn drained(c: &mut serde_json::Value) {
    let vms = c["vms"].clone();
    crate::set_field(c, "max_vms", vms);
    crate::set_field(c, "mem_mib_free", json!(0));
    crate::set_field(c, "draining", json!(true));
}

impl Host {
    pub fn drain_path(&self) -> PathBuf {
        self.cfg.root.join(DRAIN_FILE)
    }

    pub fn draining(&self) -> bool {
        self.drain_path().exists()
    }

    pub(super) fn refuse_if_draining(&self) -> Result<()> {
        if self.draining() {
            return Err(VmdError::HostFull(format!(
                "draining for a reboot ({} exists); place elsewhere",
                self.drain_path().display()
            )));
        }
        Ok(())
    }

    pub(super) fn drained_if_draining(&self, mut c: serde_json::Value) -> serde_json::Value {
        if self.draining() {
            drained(&mut c);
        }
        c
    }
}

#[cfg(test)]
mod tests {
    use super::super::tests::{fake_machine, machine};
    use super::*;

    #[test]
    fn contract_capacity_counts_evictable_memory_and_running_vcpus() {
        let ms = [
            machine("run", RunState::Running, false, 1, 1),
            machine("mem", RunState::Paused, false, 1, 1),
            machine("disk", RunState::Paused, true, 1, 1),
        ];
        // 16 GiB budget: 8 GiB resident (run + mem), 1 GiB reserved, so 7 GiB unspent.
        let c = contract_capacity(&ms, 16384, 1024, true, 8, 4096, 100);
        assert_eq!(c["mem_mib_free"], 7168 + 4096, "a paused in-memory machine can be written out");
        assert_eq!(c["vcpus_free"], 6, "only running machines use vCPUs");
        assert_eq!(c["vms"], 3);
        assert_eq!(c["max_vms"], 3 + 1, "one more default-size machine fits the unspent budget");
        let c = contract_capacity(&ms, 16384, 1024, false, 8, 4096, 100);
        assert_eq!(c["mem_mib_free"], 7168);
        assert_eq!(contract_capacity(&ms, 1 << 30, 0, true, 8, 4096, 5)["max_vms"], 5, "slot cap");
    }

    #[test]
    fn a_draining_host_reports_no_room() {
        let ms = [machine("run", RunState::Running, false, 1, 1)];
        let mut c = contract_capacity(&ms, 16384, 0, true, 8, 4096, 100);
        assert!(c["max_vms"].as_u64().unwrap() > 1);
        drained(&mut c);
        assert_eq!(c["max_vms"], 1, "the machines it has, none more");
        assert_eq!(c["mem_mib_free"], 0);
        assert_eq!(c["draining"], true);
    }

    /// A draining host starts nothing: a resume answers host_full until the marker goes.
    #[tokio::test]
    async fn a_draining_host_refuses_to_start_machines() {
        let m = fake_machine("drain", RunState::Paused, &[], 0).await;
        std::fs::write(m.root.join(DRAIN_FILE), "").unwrap();
        assert!(m.host.draining());
        let err = m.host.resume(&m.id).await.unwrap_err();
        assert!(matches!(err, VmdError::HostFull(ref msg) if msg.contains("draining")), "{err}");
        assert_eq!(m.host.capacity()["draining"], true);
        assert_eq!(m.host.contract_capacity()["max_vms"], 1);
        std::fs::remove_file(m.root.join(DRAIN_FILE)).unwrap();
        assert!(!m.host.draining());
        m.host.resume(&m.id).await.unwrap();
        std::fs::remove_dir_all(&m.root).unwrap();
    }
}
