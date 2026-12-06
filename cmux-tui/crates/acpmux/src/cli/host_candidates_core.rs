//! Tailnet machine candidate projection shared between `server/machine_join_ssh.rs` and
//! `acpmux-cli`'s `host candidates`.

use crate::tailnet::{Node, Status};
use serde::Serialize;
use serde_json::Value;

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct Candidate {
    /// The MagicDNS short name, else the host name: the peer name enroll suggests.
    pub name: String,
    /// The MagicDNS name, the host enroll dials; empty without MagicDNS.
    pub dns_name: String,
    /// The tailnet address, IPv4 first.
    pub ip: Option<String>,
    pub os: String,
    pub online: bool,
    /// The user's own machine: the same tailnet login as this one, not tagged and not shared in.
    pub mine: bool,
    /// A peer here already points at this machine (`peer` names it).
    pub already_peer: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub peer: Option<String>,
    /// That peer's URL (`ssh://[user@]host[:port]`): how this machine dials it.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub peer_url: Option<String>,
    /// With `--probe`: key-only ssh worked.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub ssh_ok: Option<bool>,
}

/// The host part of a peer URL (`ssh://[user@]host[:port]`, `ws://host:port/…`),
/// lowercased, without brackets.
pub fn url_host(url: &str) -> Option<String> {
    let (_, rest) = url.split_once("://")?;
    let authority = rest.split(['/', '?', '#']).next()?;
    let hostport = authority.rsplit('@').next()?;
    let host = match hostport.strip_prefix('[') {
        Some(v6) => v6.split(']').next()?,
        None => hostport.split(':').next()?,
    };
    (!host.is_empty()).then(|| host.trim_end_matches('.').to_ascii_lowercase())
}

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

fn mine(node: &Node, this: &Node) -> bool {
    !node.tagged() && !node.shared && node.login.is_some() && node.login == this.login
}

pub fn candidates(status: &Status, peers: &[Value]) -> Vec<Candidate> {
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
