//! What woke the guest (goal cloud-autoscale-no-knobs, census never_used `resume_inbound_soon`):
//! Freestyle resumes a paused VM on any inbound packet, and the platform learns afterwards with no
//! way to tell who sent it. Since the durable pausing notice (cmux-platform#2468), most VMs woken
//! under 30 s after a pause woke with no person client told, so the packet is the platform's, a
//! relay's or a reply to the guest's own connection (a pooled HTTPS connection's FIN, a peer's
//! ping). Right at the resume, before any pooled connection is dropped, the role reads the kernel's
//! TCP table once: a socket the peer closed reads CLOSE_WAIT, a connect in progress reads SYN_RECV,
//! and data nobody read yet sits in its receive queue. Those sockets ride along in the wake block
//! (`sockets`) as state and ports only, never an address.
//!
//! Each socket also names its owner and its peer's role, so the census can tell which connection
//! wakes paused guests: `owner` is `cmux-host` for this process's own sockets (`/proc/self/fd`),
//! else the socket's user from the table's uid column (`cmux` for the cmux user's processes:
//! acpmux, cmux-server, cmux; `root`; else `other`), never by scanning other processes (the
//! cmux-next rule, plans/cmux-next/pty-holder.md); and `peer` is `report` when the remote
//! address is one the Cloud report endpoint resolves to, `relay` when it is the machine's carrier
//! relay, else `other`. The address itself is matched in memory and never leaves the guest.

use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};

use serde_json::{Value, json};

/// At most this many sockets are kept per wake.
pub const WAKE_SOCKETS_MAX: usize = 16;

/// One socket that may have woken the guest.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct WakeSocket {
    /// `close_wait`, `syn_recv` or another state with unread data (`established`, ...).
    pub state: &'static str,
    pub local_port: u16,
    pub remote_port: u16,
    /// Bytes wait unread in its receive queue.
    pub unread: bool,
    /// Its local port is one this guest listens on: the peer dialed in.
    pub inbound: bool,
    /// Who holds it: one of [`OWNERS`] or `other`.
    pub owner: &'static str,
    /// The remote end's role: `report`, `relay` or `other`.
    pub peer: &'static str,
}

/// The names a socket's owner is kept to; any other is `other`.
pub const OWNERS: &[&str] = &["cmux-host", "cmux", "root"];

/// How a socket's owner is named: this process's own socket inodes, and the cmux user's uid.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Owners {
    pub own: Vec<u64>,
    pub cmux_uid: Option<u32>,
}

impl Owners {
    /// The owner of the socket `inode` held by user `uid`.
    pub fn name(&self, inode: u64, uid: Option<u32>) -> &'static str {
        if inode != 0 && self.own.contains(&inode) {
            return "cmux-host";
        }
        match uid {
            Some(0) => "root",
            Some(u) if Some(u) == self.cmux_uid => "cmux",
            _ => "other",
        }
    }

    /// Reads this process's socket inodes (`/proc/self/fd`) and the cmux user's uid.
    pub fn read() -> Owners {
        let own = std::fs::read_dir("/proc/self/fd")
            .map(|d| {
                d.flatten()
                    .filter_map(|fd| socket_inode(&std::fs::read_link(fd.path()).ok()?))
                    .collect()
            })
            .unwrap_or_default();
        let passwd = std::fs::read_to_string("/etc/passwd").unwrap_or_default();
        Owners { own, cmux_uid: user_uid(&passwd, "cmux") }
    }
}

/// The inode of a `socket:[N]` fd link.
fn socket_inode(link: &std::path::Path) -> Option<u64> {
    link.to_str()?.strip_prefix("socket:[")?.strip_suffix(']')?.parse().ok()
}

/// The uid of `user` in the text of `/etc/passwd`.
pub fn user_uid(passwd: &str, user: &str) -> Option<u32> {
    passwd.lines().find_map(|l| {
        let mut f = l.split(':');
        (f.next()? == user).then_some(())?;
        f.nth(1)?.parse().ok()
    })
}

/// The addresses that name a peer's role, resolved from the hosts the guest talks to.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct PeerRoles {
    pub report: Vec<IpAddr>,
    pub relay: Vec<IpAddr>,
}

impl PeerRoles {
    fn role(&self, addr: Option<IpAddr>) -> &'static str {
        let Some(addr) = addr.map(unmap) else { return "other" };
        if self.report.iter().any(|a| unmap(*a) == addr) {
            "report"
        } else if self.relay.iter().any(|a| unmap(*a) == addr) {
            "relay"
        } else {
            "other"
        }
    }
}

fn unmap(a: IpAddr) -> IpAddr {
    match a {
        IpAddr::V6(v6) => v6.to_ipv4_mapped().map_or(IpAddr::V6(v6), IpAddr::V4),
        v4 => v4,
    }
}

impl WakeSocket {
    pub fn to_json(&self) -> Value {
        json!({
            "state": self.state,
            "local_port": self.local_port,
            "remote_port": self.remote_port,
            "unread": self.unread,
            "inbound": self.inbound,
            "owner": self.owner,
            "peer": self.peer,
        })
    }
}

fn state_name(code: u8) -> &'static str {
    match code {
        0x01 => "established",
        0x02 => "syn_sent",
        0x03 => "syn_recv",
        0x04 => "fin_wait1",
        0x05 => "fin_wait2",
        0x06 => "time_wait",
        0x07 => "close",
        0x08 => "close_wait",
        0x09 => "last_ack",
        0x0A => "listen",
        0x0B => "closing",
        _ => "unknown",
    }
}

struct Row {
    state: u8,
    local_port: u16,
    remote: Option<IpAddr>,
    remote_port: u16,
    rx: u64,
    uid: Option<u32>,
    inode: u64,
}

/// A `/proc/net/tcp{,6}` address: 8 hex digits (one little-endian word) or 32 (four of them).
fn addr(hex: &str) -> Option<IpAddr> {
    let word = |w: &str| u32::from_str_radix(w, 16).ok().map(u32::swap_bytes);
    match hex.len() {
        8 => Some(IpAddr::V4(Ipv4Addr::from(word(hex)?))),
        32 => {
            let mut b = [0u8; 16];
            for (out, w) in b.chunks_exact_mut(4).zip(hex.as_bytes().chunks_exact(8)) {
                out.copy_from_slice(&word(std::str::from_utf8(w).ok()?)?.to_be_bytes());
            }
            Some(IpAddr::V6(Ipv6Addr::from(b)))
        }
        _ => None,
    }
}

/// One `/proc/net/tcp{,6}` line: `sl local rem st tx:rx tr:when retr uid timeout inode ...`;
/// None for the header or a bad line.
fn row(line: &str) -> Option<Row> {
    let mut f = line.split_whitespace();
    let _sl = f.next()?.strip_suffix(':')?;
    let port = |addr: &str| u16::from_str_radix(addr.rsplit_once(':')?.1, 16).ok();
    let local_port = port(f.next()?)?;
    let rem = f.next()?;
    let remote_port = port(rem)?;
    let remote = addr(rem.rsplit_once(':')?.0);
    let state = u8::from_str_radix(f.next()?, 16).ok()?;
    let rx = u64::from_str_radix(f.next()?.split_once(':')?.1, 16).ok()?;
    let uid = f.nth(2).and_then(|u| u.parse().ok());
    let inode = f.nth(1).and_then(|i| i.parse().ok()).unwrap_or(0);
    Some(Row { state, local_port, remote, remote_port, rx, uid, inode })
}

/// The sockets of `tables` (the text of `/proc/net/tcp` and `/proc/net/tcp6`) that may have woken
/// the guest: CLOSE_WAIT, SYN_RECV, or any non-listening socket with unread data. At most
/// WAKE_SOCKETS_MAX, CLOSE_WAIT and SYN_RECV first.
pub fn wake_sockets(tables: &[&str]) -> Vec<WakeSocket> {
    wake_sockets_named(tables, &Owners::default(), &PeerRoles::default())
}

/// [`wake_sockets`], each socket named by `owners` and `peers`.
pub fn wake_sockets_named(tables: &[&str], owners: &Owners, peers: &PeerRoles) -> Vec<WakeSocket> {
    let rows: Vec<Row> = tables.iter().flat_map(|t| t.lines().filter_map(row)).collect();
    let listening: Vec<u16> =
        rows.iter().filter(|r| r.state == 0x0A).map(|r| r.local_port).collect();
    let mut out: Vec<WakeSocket> = rows
        .iter()
        .filter(|r| r.state != 0x0A && (r.state == 0x08 || r.state == 0x03 || r.rx > 0))
        .map(|r| WakeSocket {
            state: state_name(r.state),
            local_port: r.local_port,
            remote_port: r.remote_port,
            unread: r.rx > 0,
            inbound: listening.contains(&r.local_port),
            owner: owners.name(r.inode, r.uid),
            peer: peers.role(r.remote),
        })
        .collect();
    out.sort_by_key(|s| match s.state {
        "close_wait" => 0,
        "syn_recv" => 1,
        _ => 2,
    });
    out.truncate(WAKE_SOCKETS_MAX);
    out
}

/// The addresses `host` (`name` or `name:port`; port 443 when absent) resolves to, none on failure.
pub fn resolve(host: &str) -> Vec<IpAddr> {
    let target = if host.contains(':') { host.to_owned() } else { format!("{host}:443") };
    std::net::ToSocketAddrs::to_socket_addrs(&target)
        .map(|a| a.map(|s| s.ip()).collect())
        .unwrap_or_default()
}

/// The host of an `https://host[:port]/...` or `relay+do://host/...` URL.
pub fn url_host(url: &str) -> Option<&str> {
    let rest = url.split_once("://")?.1;
    let host = rest.split(['/', '?', '#']).next()?;
    (!host.is_empty()).then_some(host)
}

/// The TCP tables of this guest, read now: the first thing a resume does (a peer's close reads
/// CLOSE_WAIT only until the pooled connection is dropped).
pub struct TcpSnapshot {
    v4: String,
    v6: String,
}

impl TcpSnapshot {
    pub fn read() -> TcpSnapshot {
        TcpSnapshot {
            v4: std::fs::read_to_string("/proc/net/tcp").unwrap_or_default(),
            v6: std::fs::read_to_string("/proc/net/tcp6").unwrap_or_default(),
        }
    }

    /// The wake sockets of this snapshot, named by owner (this process's sockets read now, while
    /// they are open) and by
    /// `peers` (resolved earlier: no DNS on the resume path). An empty list where the tables could
    /// not be read.
    pub fn named(&self, peers: &PeerRoles) -> Value {
        let tables = [self.v4.as_str(), self.v6.as_str()];
        let bare = wake_sockets(&tables);
        if bare.is_empty() {
            return Value::Array(vec![]);
        }
        let owners = Owners::read();
        Value::Array(
            wake_sockets_named(&tables, &owners, peers).iter().map(WakeSocket::to_json).collect(),
        )
    }
}

impl PeerRoles {
    /// Resolves the report hosts (the api origin's, the platform edge's) and the carrier relay's.
    pub fn resolve_hosts(report_hosts: &[&str], relay_hosts: &[&str]) -> PeerRoles {
        PeerRoles {
            report: report_hosts.iter().flat_map(|h| resolve(h)).collect(),
            relay: relay_hosts.iter().flat_map(|h| resolve(h)).collect(),
        }
    }
}

/// The addresses that name a wake socket's peer, learned once a session is live ([`learn_peers`]).
static PEERS: std::sync::Mutex<PeerRoles> =
    std::sync::Mutex::new(PeerRoles { report: Vec::new(), relay: Vec::new() });

/// Resolves the report endpoint (the api origin and the platform edge) and the relay of the
/// carrier (`carrier.json`'s `relay`), for the wake sockets of later resumes. Called once a
/// session is live: never on the resume path, where DNS may not answer yet.
pub fn learn_peers(paths: &crate::config::Paths, api_origin: &str) {
    if cfg!(test) {
        return;
    }
    let edge = url_host(super::client::EDGE_TOKEN_URL);
    let report: Vec<&str> = url_host(api_origin).into_iter().chain(edge).collect();
    let relay_url = std::fs::read_to_string(paths.at(crate::carrier_entry::CARRIER_FILE))
        .ok()
        .and_then(|t| serde_json::from_str::<Value>(&t).ok())
        .and_then(|v| v.get("relay").and_then(Value::as_str).map(str::to_owned));
    let relay: Vec<&str> = relay_url.as_deref().and_then(url_host).into_iter().collect();
    let peers = PeerRoles::resolve_hosts(&report, &relay);
    *PEERS.lock().unwrap_or_else(|e| e.into_inner()) = peers;
}

/// Reads this guest's TCP tables now (an empty list where they cannot be read), owners named and
/// peers named by what [`learn_peers`] last resolved.
pub fn read_wake_sockets() -> Value {
    let peers = PEERS.lock().unwrap_or_else(|e| e.into_inner()).clone();
    TcpSnapshot::read().named(&peers)
}
