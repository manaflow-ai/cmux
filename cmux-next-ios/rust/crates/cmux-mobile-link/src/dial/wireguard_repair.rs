//! The tunnel's loss repair as a link sees it: its counters for the link's path report, and a
//! local log line each time Auto turns the repair data on or off.
//!
//! The lines stay in this device's log; nothing here is sent anywhere. They say what turned the
//! repair data on (segments sent again, or datagrams lost on the way in) and what it cost
//! (repair bytes beside data bytes), which no other line on either end says.

use std::time::Duration;

use cmux_wg::{RepairWatch, WgNet};

use super::Guard;

/// While the repair data is on, its counters are logged this often: an upload that runs
/// inside one on-period is then read from the lines around it.
const BEAT: Duration = Duration::from_secs(10);

/// The loss repair counters of the tunnel a link's `transport` holds ([`Guard`]), for the link's
/// path report ([`crate::link_proof`]): `None` for another transport, or once the tunnel is gone.
pub(crate) fn repair_of(transport: &(dyn std::any::Any + Send)) -> Option<crate::link_proof::RepairCounts> {
    let net = transport.downcast_ref::<Guard>()?.session.net().ok()?;
    let stats = net.ultra_stats();
    Some(crate::link_proof::RepairCounts { turned_on: stats.auto_on, rebuilt: stats.recovered })
}

/// `started`, with its repair turns logged for as long as the tunnel lives.
pub(super) fn log<E>(started: Result<WgNet, E>) -> Result<WgNet, E> {
    if let Ok(net) = &started {
        tokio::spawn(follow(net.repair_watch()));
    }
    started
}

async fn follow(mut watch: RepairWatch) {
    let mut on = false;
    loop {
        let turn =
            if on { tokio::time::timeout(BEAT, watch.turned()).await } else { Ok(watch.turned().await) };
        match turn {
            Ok(None) => return,
            Ok(Some(state)) => {
                on = state.on;
                tracing::info!(
                    on,
                    why = ?state.why,
                    resent = state.resent,
                    lost = state.lost,
                    gaps = state.gaps,
                    turned_on = state.stats.auto_on,
                    rebuilt = state.stats.recovered,
                    repair_bytes = state.stats.overhead_bytes,
                    data_bytes = state.stats.data_bytes,
                    "link repair turned"
                );
            }
            Err(_) => {
                let Some(stats) = watch.stats() else { return };
                tracing::info!(
                    turned_on = stats.auto_on,
                    rebuilt = stats.recovered,
                    repair_bytes = stats.overhead_bytes,
                    data_bytes = stats.data_bytes,
                    "link repair still on"
                );
            }
        }
    }
}
