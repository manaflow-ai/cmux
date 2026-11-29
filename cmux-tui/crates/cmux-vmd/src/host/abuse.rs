//! Abuse handling on the host: quarantine and release, the `GET /v1/abuse` report, and the sweep
//! that quarantines a machine whose limits' drops pass a threshold. The limits themselves are
//! nftables rules (`net::Limits`); this is what reads and acts on their counters.

use std::collections::HashMap;
use std::sync::Arc;
use std::time::Duration;

use serde_json::json;

use super::{Host, MachineMeta, Result, VmdError, now_ms, write_json};
use crate::net::{self, Slot};

/// How often the abuse sweep reads every slot's counters (only with a quarantine threshold set).
pub const ABUSE_SWEEP: Duration = Duration::from_secs(10);
/// Label a quarantined machine carries: why, and who or what cut it off.
pub const QUARANTINE_LABEL: &str = "cmux.vmd/quarantined";

/// Start the sweep when a quarantine threshold is set.
pub(super) fn spawn_sweep(host: &Arc<Host>) {
    if host.cfg.quarantine_smtp > 0 || host.cfg.quarantine_rate > 0 {
        let weak = Arc::downgrade(host);
        host.scope.spawn_until_cancelled("abuse-sweep", async move {
            let mut tick = tokio::time::interval(ABUSE_SWEEP);
            tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
            let mut last = HashMap::new();
            loop {
                tick.tick().await;
                let Some(host) = weak.upgrade() else { return };
                host.abuse_sweep(&mut last).await;
            }
        });
    }
}

impl Host {
    /// Cut a machine off the network (every packet to or from it dropped, established flows
    /// too) and label it with `reason`. It keeps running, so its disk and processes can be read
    /// for an abuse report. Survives a daemon restart; [`Host::release`] undoes it.
    pub async fn quarantine(&self, id: &str, reason: &str) -> Result<MachineMeta> {
        let reason = reason.trim();
        if reason.is_empty() || reason.len() > 200 {
            return Err(VmdError::InvalidInput(
                "a quarantine needs a reason of 1-200 bytes".into(),
            ));
        }
        let lock = self.machine_lock(id);
        let _g = lock.lock().await;
        let m = self.machine(id)?;
        net::quarantine(&Slot { n: m.slot }).await?;
        self.set_label(id, Some(format!("{reason} (at {})", now_ms()))).await
    }

    /// Put a quarantined machine back on its own egress policy.
    pub async fn release(&self, id: &str) -> Result<MachineMeta> {
        let lock = self.machine_lock(id);
        let _g = lock.lock().await;
        let m = self.machine(id)?;
        net::release(&Slot { n: m.slot }).await?;
        self.set_label(id, None).await
    }

    async fn set_label(&self, id: &str, quarantined: Option<String>) -> Result<MachineMeta> {
        let meta = {
            let mut st = self.lock_state();
            let m = st.machines.get_mut(id).ok_or(VmdError::MachineNotFound)?;
            match quarantined {
                Some(v) => m.labels.insert(QUARANTINE_LABEL.to_owned(), v),
                None => m.labels.remove(QUARANTINE_LABEL),
            };
            m.clone()
        };
        write_json(&self.machine_dir(id).join("meta.json"), &meta).await?;
        Ok(meta)
    }

    /// Each machine's abuse counters, egress address and quarantine: what an abuse report is
    /// matched against (`GET /v1/abuse`).
    pub async fn abuse(&self) -> Result<serde_json::Value> {
        let counts = net::abuse_counters().await?;
        let limits = net::limits();
        let machines: Vec<serde_json::Value> = self
            .list()
            .into_iter()
            .map(|m| {
                let slot = Slot { n: m.slot };
                json!({
                    "id": m.id,
                    "name": m.name,
                    "slot": m.slot,
                    "egress": m.egress,
                    "egress_ip": limits.egress_ip(&slot).map(|ip| ip.to_string()),
                    "quarantined": m.labels.get(QUARANTINE_LABEL),
                    "dropped": counts.get(&m.slot).copied().unwrap_or_default(),
                })
            })
            .collect();
        Ok(json!({
            "limits": {
                "block_smtp": limits.block_smtp,
                "new_conns_per_sec": limits.new_conns_per_sec,
                "egress_mbit": limits.egress_mbit,
                "egress_pool": limits.egress_pool.iter().map(|ip| ip.to_string()).collect::<Vec<_>>(),
                "quarantine_smtp": self.cfg.quarantine_smtp,
                "quarantine_rate": self.cfg.quarantine_rate,
            },
            "machines": machines,
        }))
    }

    /// One abuse sweep: quarantine machines whose drops since the last sweep reach a threshold.
    /// `last` holds each slot's counts from the previous sweep. Returns who it quarantined.
    pub async fn abuse_sweep(&self, last: &mut HashMap<u16, net::AbuseCounts>) -> Vec<String> {
        let counts = match net::abuse_counters().await {
            Ok(c) => c,
            Err(e) => {
                eprintln!("cmux-vmd: abuse sweep could not read counters: {e:#}");
                return Vec::new();
            }
        };
        let machines = self.list();
        let mut cut = Vec::new();
        for m in machines.iter().filter(|m| !m.labels.contains_key(QUARANTINE_LABEL)) {
            let now = counts.get(&m.slot).copied().unwrap_or_default();
            let before = last.get(&m.slot).copied().unwrap_or_default();
            let reason =
                sweep_reason(self.cfg.quarantine_smtp, self.cfg.quarantine_rate, now, before);
            if let Some(reason) = reason {
                match self.quarantine(&m.id, &reason).await {
                    Ok(_) => {
                        eprintln!("cmux-vmd: quarantined {} (slot {}): {reason}", m.id, m.slot);
                        cut.push(m.id.clone());
                    }
                    Err(e) => eprintln!("cmux-vmd: quarantine of {} failed: {e}", m.id),
                }
            }
        }
        *last = counts;
        cut
    }
}

/// Why one abuse sweep quarantines a machine, from its counts now and at the last sweep, or
/// `None`. A threshold of 0 is off. A rebuilt chain resets its counters, so a count below the last
/// one starts over.
fn sweep_reason(
    smtp_at: u64,
    rate_at: u64,
    now: net::AbuseCounts,
    before: net::AbuseCounts,
) -> Option<String> {
    let delta = |now: u64, before: u64| if now >= before { now - before } else { now };
    let smtp = delta(now.smtp_packets, before.smtp_packets);
    let rate = delta(now.rate_packets, before.rate_packets);
    let window = ABUSE_SWEEP.as_secs();
    if smtp_at > 0 && smtp >= smtp_at {
        Some(format!("auto: {smtp} tcp/25 attempts in {window}s"))
    } else if rate_at > 0 && rate >= rate_at {
        Some(format!("auto: {rate} new connections over the rate limit in {window}s"))
    } else {
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sweep_quarantines_on_a_window_over_threshold_only() {
        use net::AbuseCounts as C;
        let c = |smtp, rate| C { smtp_packets: smtp, rate_packets: rate, ..C::default() };
        // Off: no threshold, no quarantine however much was dropped.
        assert_eq!(sweep_reason(0, 0, c(1000, 1000), c(0, 0)), None);
        // The window's delta counts, not the running total.
        assert_eq!(sweep_reason(5, 0, c(104, 0), c(100, 0)), None);
        assert!(sweep_reason(5, 0, c(105, 0), c(100, 0)).unwrap().contains("5 tcp/25"));
        assert!(sweep_reason(0, 50, c(0, 80), c(0, 20)).unwrap().contains("60 new connections"));
        // A reset counter (chain rebuilt) counts from zero, not as a huge wrap.
        assert_eq!(sweep_reason(5, 0, c(3, 0), c(100, 0)), None);
        assert!(sweep_reason(5, 0, c(7, 0), c(100, 0)).is_some());
    }
}
