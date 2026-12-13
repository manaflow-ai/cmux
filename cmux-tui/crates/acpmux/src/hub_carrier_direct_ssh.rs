//! The direct path over an ssh `-L` forward: a machine whose tailnet drops the direct port
//! (`rejected due to acl`; tcp:22 is allowed) is reached through ssh to its own loopback port.
//! The carrier asks nothing of the tailnet policy. Leo, 2026-12-12: "we shouldnt need tailnet
//! policiy for these".
//!
//! `ACPMUX_DIRECT_SSH=MACHINE=SSHHOST[:PORT],...` (MACHINE is a `daemonId` or the name the hub's
//! address book lists it by; PORT is its `directPort`, 47791 when left out). For each, this keeps
//! `ssh -N -L 127.0.0.1:FREE:127.0.0.1:PORT SSHHOST` running and, once that port accepts,
//! names it the machine's direct route ([`super::HubCarrier::set_direct_route`]): the dial
//! first tries it with the same pinned Noise handshake, and sshd's loopback source is one the far
//! direct listener admits. When ssh exits the route is removed (a dial then rides the relay at
//! once, no 250 ms connect to a dead port) and ssh starts again after [`RESTART`].

use std::net::SocketAddr;
use std::sync::{Arc, Weak};
use std::time::Duration;

use super::HubCarrier;

pub(crate) const DEFAULT_PORT: u16 = 47791;
const RESTART: Duration = Duration::from_secs(5);
const UP_BOUND: Duration = Duration::from_secs(20);

#[derive(Debug, PartialEq, Eq, Clone)]
pub(crate) struct Entry {
    pub machine: String,
    pub host: String,
    pub port: u16,
}

pub(crate) fn parse(spec: &str) -> Vec<Entry> {
    spec.split(',')
        .filter_map(|item| {
            let (machine, target) = item.trim().split_once('=')?;
            let (host, port) = match target.rsplit_once(':') {
                Some((host, port)) => (host, port.parse().ok().filter(|p| *p != 0)?),
                None => (target, DEFAULT_PORT),
            };
            let host = crate::hosts::checked_host(host).ok()?.to_owned();
            (!machine.is_empty()).then(|| Entry { machine: machine.to_owned(), host, port })
        })
        .collect()
}

pub(crate) fn from_env() -> Vec<Entry> {
    std::env::var("ACPMUX_DIRECT_SSH").map(|v| parse(&v)).unwrap_or_default()
}

fn free_port() -> Option<u16> {
    let probe = std::net::TcpListener::bind(("127.0.0.1", 0)).ok()?;
    Some(probe.local_addr().ok()?.port())
}

/// Keep each entry's forward and route while `carrier` lives. `daemon_of` maps an entry's machine
/// to its `daemonId` (itself when the book does not know it).
pub(crate) fn keep(
    carrier: &Arc<HubCarrier>,
    entries: Vec<Entry>,
    daemon_of: Arc<dyn Fn(&str) -> String + Send + Sync>,
) {
    for entry in entries {
        let weak: Weak<HubCarrier> = Arc::downgrade(carrier);
        let daemon_of = daemon_of.clone();
        super::direct::scope().spawn_named("hub carrier ssh direct", async move {
            loop {
                let Some(carrier) = weak.upgrade() else { return };
                drop(carrier);
                run_once(&weak, &entry, &*daemon_of).await;
                tokio::time::sleep(RESTART).await;
            }
        });
    }
}

async fn run_once(
    weak: &Weak<HubCarrier>,
    entry: &Entry,
    daemon_of: &(dyn Fn(&str) -> String + Send + Sync),
) {
    let Some(port) = free_port() else { return };
    let mut child = match tokio::process::Command::new("ssh")
        .args(["-N", "-T", "-o", "BatchMode=yes", "-o", "ExitOnForwardFailure=yes"])
        .args(["-o", "ServerAliveInterval=10", "-o", "ServerAliveCountMax=3"])
        .args(["-o", "ConnectTimeout=10", "-o", "ControlPath=none"])
        .arg("-L")
        .arg(format!("127.0.0.1:{port}:127.0.0.1:{}", entry.port))
        .arg(&entry.host)
        .stdin(std::process::Stdio::null())
        .kill_on_drop(true)
        .spawn()
    {
        Ok(child) => child,
        Err(e) => {
            tracing::warn!("hub carrier ssh direct: no ssh: {e}");
            return;
        }
    };
    let address: SocketAddr = ([127, 0, 0, 1], port).into();
    let up = async {
        loop {
            // bounded: a loopback connect; the whole loop runs under UP_BOUND below.
            if tokio::net::TcpStream::connect(address).await.is_ok() {
                return;
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    };
    let daemon = daemon_of(&entry.machine);
    if tokio::time::timeout(UP_BOUND, up).await.is_ok() {
        if let Some(carrier) = weak.upgrade() {
            carrier.set_direct_route(&daemon, address);
            carrier.clear_direct_miss(&daemon);
            tracing::info!(
                "hub carrier ssh direct: {} via ssh {} on {address}",
                entry.machine,
                entry.host
            );
        }
        // bounded: the forward lives as long as ssh; ServerAliveInterval=10 x CountMax=3 ends a
        // dead link in 30 s, and kill_on_drop ends it with the carrier.
        let _ = child.wait().await;
        if let Some(carrier) = weak.upgrade() {
            carrier.remove_direct_route(&daemon, address);
        }
        tracing::warn!(
            "hub carrier ssh direct: ssh to {} ended; the relay until it is up",
            entry.host
        );
    } else {
        tracing::warn!("hub carrier ssh direct: ssh to {} not up in {UP_BOUND:?}", entry.host);
        let _ = child.kill().await;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_machines_hosts_and_ports() {
        assert_eq!(
            parse("a=host1, b=host2:5000,bad,=x,c=h:0"),
            vec![
                Entry { machine: "a".into(), host: "host1".into(), port: 47791 },
                Entry { machine: "b".into(), host: "host2".into(), port: 5000 },
            ]
        );
    }
}
