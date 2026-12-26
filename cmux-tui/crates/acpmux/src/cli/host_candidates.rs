//! `acpmux host candidates`: the tailnet's machines that Add Machine can
//! offer (plans/cmux-next/add-machine-DESIGN.md), each marked when a peer
//! here already points at it. `--probe` also tries key-only ssh to each
//! online machine of the user's own (same login, not tagged, not shared
//! in), a few at a time and at most [`MAX_PROBES`].

use crate::client::Client;
use crate::host_enroll::SshFailure;
use crate::host_peering::{Io, Live, Ran};
use crate::hosts::checked_host;
use crate::output::print_json;
use crate::tailnet::{Node, Status};
use anyhow::Result;
use serde::Serialize;
use serde_json::{Value, json};
use std::sync::atomic::{AtomicUsize, Ordering};

/// How many ssh probes run at once.
const PROBES_AT_ONCE: usize = 8;
/// The most machines one `--probe` tries; the rest stay unprobed.
pub(crate) const MAX_PROBES: usize = 32;

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub(crate) struct Candidate {
    /// The MagicDNS short name, else the host name: the peer name enroll
    /// suggests.
    pub name: String,
    /// The MagicDNS name, the host enroll dials; empty without MagicDNS.
    pub dns_name: String,
    /// The tailnet address, IPv4 first.
    pub ip: Option<String>,
    pub os: String,
    pub online: bool,
    /// The user's own machine: the same tailnet login as this one, not
    /// tagged and not shared in. Only these are probed.
    pub mine: bool,
    /// A peer here already points at this machine (`peer` names it).
    pub already_peer: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub peer: Option<String>,
    /// That peer's URL (`ssh://[user@]host[:port]`): how this machine dials it.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub peer_url: Option<String>,
    /// With `--probe`: key-only ssh worked. Not tried for an offline machine,
    /// one that is not [`Candidate::mine`], or one past [`MAX_PROBES`].
    /// Also unknown when host-key verification needs explicit first contact:
    /// Add Machine may offer it, but a background probe never accepts an unknown key.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub ssh_ok: Option<bool>,
}

/// The host part of a peer URL (`ssh://[user@]host[:port]`, `ws://host:port/…`),
/// lowercased, without brackets.
pub(crate) fn url_host(url: &str) -> Option<String> {
    let (_, rest) = url.split_once("://")?;
    let authority = rest.split(['/', '?', '#']).next()?;
    let hostport = authority.rsplit('@').next()?;
    let host = match hostport.strip_prefix('[') {
        Some(v6) => v6.split(']').next()?,
        None => hostport.split(':').next()?,
    };
    (!host.is_empty()).then(|| host.trim_end_matches('.').to_ascii_lowercase())
}

/// The name and URL of the peer whose URL points at `node`, by MagicDNS name,
/// short name, host name or tailnet IP.
fn peer_for(node: &Node, peers: &[Value]) -> Option<(String, String)> {
    let mut names = vec![node.dns_name.clone(), node.short_name(), node.host_name.clone()];
    names.extend(node.ips.iter().map(ToString::to_string));
    let names: Vec<String> =
        names.into_iter().filter(|n| !n.is_empty()).map(|n| n.to_ascii_lowercase()).collect();
    peers.iter().find_map(|p| {
        let url = p.get("url").and_then(Value::as_str)?;
        let target = crate::peer::ssh_target(url).ok()?;
        let host = url_host(url)?;
        names.contains(&host).then(|| {
            let canonical = if target.port == crate::peer::SSH_PEER_PORT {
                format!("ssh://{}", target.destination)
            } else {
                format!("ssh://{}:{}", target.destination, target.port)
            };
            (p.get("name").and_then(Value::as_str).unwrap_or("").to_owned(), canonical)
        })
    })
}

/// Whether `node` is the user's own: the login of this machine, untagged
/// and not shared in from another tailnet.
fn mine(node: &Node, this: &Node) -> bool {
    !node.tagged() && !node.shared && node.login.is_some() && node.login == this.login
}

pub(crate) fn candidates(status: &Status, peers: &[Value]) -> Vec<Candidate> {
    status
        .peers
        .iter()
        .map(|node| {
            let (peer, peer_url) = peer_for(node, peers).unzip();
            Candidate {
                name: node.short_name(),
                dns_name: node.dns_name.clone(),
                ip: node.dial_ip().map(|ip| ip.to_string()),
                os: node.os.clone(),
                online: node.online,
                mine: mine(node, &status.this),
                already_peer: peer.is_some(),
                peer,
                peer_url,
                ssh_ok: None,
            }
        })
        .collect()
}

/// Reject unknown keys even when the user's configuration accepts new keys.
/// Keep error diagnostics available for classification under quiet configurations.
pub(crate) fn probe_argv(target: &str) -> Result<Vec<String>> {
    let target = checked_host(target)?;
    Ok([
        "-o",
        "BatchMode=yes",
        "-o",
        "ConnectTimeout=5",
        "-o",
        "StrictHostKeyChecking=yes",
        "-o",
        "UpdateHostKeys=no",
        "-o",
        "LogLevel=ERROR",
        "--",
        target,
        "true",
    ]
    .iter()
    .map(|s| s.to_string())
    .collect())
}

/// Try ssh to the user's own online candidates (at most [`MAX_PROBES`]),
/// [`PROBES_AT_ONCE`] at a time.
pub(crate) fn probe_all(list: &mut [Candidate], ssh: &(impl Fn(&[String]) -> Ran + Sync)) {
    let targets: Vec<(usize, Vec<String>)> = list
        .iter()
        .enumerate()
        .filter(|(_, c)| c.online && c.mine)
        .filter_map(|(i, c)| {
            let target = if c.dns_name.is_empty() { c.ip.clone()? } else { c.dns_name.clone() };
            Some((i, probe_argv(&target).ok()?))
        })
        .take(MAX_PROBES)
        .collect();
    let next = AtomicUsize::new(0);
    let results: Vec<(usize, Option<bool>)> = std::thread::scope(|scope| {
        let workers: Vec<_> = (0..PROBES_AT_ONCE.min(targets.len()))
            .map(|_| {
                scope.spawn(|| {
                    let mut done = Vec::new();
                    while let Some((i, argv)) = targets.get(next.fetch_add(1, Ordering::SeqCst)) {
                        let result = ssh(argv);
                        let verified = if !result.ok
                            && SshFailure::of(&result.stderr) == SshFailure::HostKeyUnknown
                        {
                            None
                        } else {
                            Some(result.ok)
                        };
                        done.push((*i, verified));
                    }
                    done
                })
            })
            .collect();
        workers.into_iter().flat_map(|w| w.join().unwrap_or_default()).collect()
    });
    for &(i, _) in &targets {
        list[i].ssh_ok = Some(false);
    }
    for (i, ok) in results {
        list[i].ssh_ok = ok;
    }
}

pub(crate) async fn list_with(
    io: &(impl Io + Sync),
    probe: bool,
) -> Result<(String, Vec<Candidate>)> {
    // An administrator's DisableDeviceDiscovery: nothing on the network is looked for or listed.
    if cmux_config::managed::locked("DisableDeviceDiscovery") {
        return Ok(("DisabledByOrganization".into(), Vec::new()));
    }
    let status = io.tailscale()?;
    let reply = io.rpc("_acpmux/peers", json!({})).await?;
    let peers = reply.get("peers").and_then(Value::as_array).cloned().unwrap_or_default();
    let mut list = candidates(&status, &peers);
    if probe {
        probe_all(&mut list, &|argv| io.ssh(argv));
    }
    Ok((status.backend_state, list))
}

pub(crate) async fn run(client: &Client, probe: bool, json_out: bool) -> Result<()> {
    crate::host_enroll::lead_process_group_if_asked();
    let (tailnet, list) = list_with(&Live(Some(client)), probe).await?;
    if json_out {
        print_json(&json!({"tailnet": tailnet, "candidates": list}));
        return Ok(());
    }
    if list.is_empty() {
        println!("no other machines on the tailnet ({tailnet})");
    }
    for c in &list {
        println!(
            "{:<20} {:<40} {:<16} {:<8} {:<8} {}{}",
            c.name,
            c.dns_name,
            c.ip.as_deref().unwrap_or("-"),
            c.os,
            if c.online { "online" } else { "offline" },
            c.peer.as_deref().map(|p| format!("peer {p}")).unwrap_or_default(),
            match c.ssh_ok {
                Some(true) => "  ssh ok",
                Some(false) => "  no ssh",
                None => "",
            },
        );
    }
    Ok(())
}

#[cfg(all(test, acpmux_tests_cli))]
#[path = "host_candidates_tests.rs"]
mod tests;
