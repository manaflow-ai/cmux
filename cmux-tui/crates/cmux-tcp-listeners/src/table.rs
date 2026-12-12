//! Listening ports in the text tables that port tools print, whichever
//! tool and OS printed them, and the `ss`-style rows the daemon's
//! `machine-listening-tcp` answer carries on every OS.
//!
//! The tools disagree on two things this reader has to get right:
//!
//! - The host/port separator. `ss`, Linux `netstat` and `lsof` print
//!   `host:port` (`127.0.0.1:631`, `[::1]:631`, `:::22`, `*:631`); macOS
//!   and BSD `netstat` print `host.port` (`127.0.0.1.631`, `::1.631`,
//!   `*.631`). Both are read: a field counts as an endpoint only when the
//!   part before the separator is an address (`*`, IPv4 or IPv6, a
//!   `%scope` and brackets allowed), so `python3.11` or `0x1f2e` never do.
//! - Which rows are listeners. macOS `netstat` has no `-l` (it ignores it
//!   and prints connections), so only rows that say `LISTEN` count: `ss`,
//!   `netstat` and `lsof` (`(LISTEN)`) all print the state.

use std::fmt::Write as _;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};

use crate::Listener;

/// The distinct listening ports in `table` (output of `ss -ltn`, Linux
/// `netstat -ltn`, macOS/BSD `netstat -an[v] -p tcp`, `lsof -iTCP
/// -sTCP:LISTEN`, or the daemon's own `ss`-style rows), ascending.
pub fn listening_ports(table: &str) -> Vec<u16> {
    let mut out: Vec<u16> = table
        .lines()
        .filter(|line| says_listen(line))
        .filter_map(|line| line.split_whitespace().find_map(endpoint_port))
        .collect();
    out.sort_unstable();
    out.dedup();
    out
}

fn says_listen(line: &str) -> bool {
    line.split_whitespace().any(|field| field == "LISTEN" || field == "(LISTEN)")
}

/// The port of an endpoint field (`host:port` or `host.port`), or `None`
/// when the field is not one (a count, a process name, `0.0.0.0:*`).
pub fn endpoint_port(field: &str) -> Option<u16> {
    endpoint(field).map(|(_, port)| port)
}

/// An endpoint field's host (`None`: the `*` wildcard) and port.
fn endpoint(field: &str) -> Option<(Option<IpAddr>, u16)> {
    [':', '.'].into_iter().find_map(|separator| {
        let (host, port) = field.rsplit_once(separator)?;
        if port.is_empty() || !port.bytes().all(|b| b.is_ascii_digit()) {
            return None;
        }
        let port: u16 = port.parse().ok().filter(|port| *port > 0)?;
        address(host).map(|address| (address, port))
    })
}

/// `Some(None)` for `*`, `Some(Some(ip))` for an address, `None` otherwise.
fn address(host: &str) -> Option<Option<IpAddr>> {
    if host == "*" {
        return Some(None);
    }
    // `[fd7a::1]%wg0`, `127.0.0.53%lo`, `fe80::1%lo0`: the scope is not
    // part of the address.
    let host = host.split_once('%').map_or(host, |(address, _)| address);
    let host = host.strip_prefix('[').and_then(|h| h.strip_suffix(']')).unwrap_or(host);
    if let Ok(v4) = host.parse::<Ipv4Addr>() {
        return Some(Some(IpAddr::V4(v4)));
    }
    host.parse::<Ipv6Addr>().ok().map(|v6| Some(IpAddr::V6(v6)))
}

/// The listeners in BSD/macOS `netstat -an -p tcp` output (its LISTEN
/// rows; `*` is the wildcard of the row's family: `tcp4` IPv4, `tcp6` and
/// `tcp46` IPv6, `tcp46` dual stack). No uid: netstat does not print it.
/// macOS netstat shortens long IPv6 addresses, so an address may be a
/// prefix of the real one; the port is exact.
pub fn bsd_netstat_listeners(table: &str) -> Vec<Listener> {
    table
        .lines()
        .filter(|line| says_listen(line))
        .filter_map(|line| {
            let mut fields = line.split_whitespace();
            let proto = fields.next()?;
            let (host, port) = fields.find_map(endpoint)?;
            let v6 = proto.contains('6');
            let addr = host.unwrap_or(if v6 {
                IpAddr::V6(Ipv6Addr::UNSPECIFIED)
            } else {
                IpAddr::V4(Ipv4Addr::UNSPECIFIED)
            });
            Some(Listener { addr, port, uid: 0, v4_too: proto == "tcp46" })
        })
        .collect()
}

/// A process that holds a listening socket.
#[derive(Clone, Debug, PartialEq)]
pub struct Holder {
    pub command: String,
    pub pid: i32,
    pub fd: i32,
}

/// `ss -H -ltnp`-style rows for `listeners`, one per distinct local
/// endpoint, ordered by port then address:
/// `LISTEN 0 0 127.0.0.1:631 0.0.0.0:* users:(("cupsd",pid=1,fd=7))`.
/// `holders` pairs a listener with a process that holds it; a listener
/// without one (another user's, on macOS) has no `users:` field.
pub fn ss_rows(listeners: &[Listener], holders: &[(Listener, Holder)]) -> String {
    let mut endpoints: Vec<(u16, IpAddr)> = listeners
        .iter()
        .chain(holders.iter().map(|(listener, _)| listener))
        .map(|l| (l.port, l.addr))
        .collect();
    endpoints.sort_unstable();
    endpoints.dedup();
    let mut out = String::new();
    for (port, addr) in endpoints {
        let local = SocketAddr::new(addr, port);
        let peer = if addr.is_ipv4() { "0.0.0.0:*" } else { "[::]:*" };
        let _ = write!(out, "LISTEN 0 0 {local} {peer}");
        let mut users: Vec<&Holder> = holders
            .iter()
            .filter(|(l, _)| (l.port, l.addr) == (port, addr))
            .map(|(_, holder)| holder)
            .collect();
        users.sort_unstable_by_key(|h| (h.pid, h.fd));
        users.dedup();
        if !users.is_empty() {
            out.push_str(" users:(");
            for (index, h) in users.iter().enumerate() {
                if index > 0 {
                    out.push(',');
                }
                let command: String = h
                    .command
                    .chars()
                    .map(|c| if c == '"' || c.is_control() { '?' } else { c })
                    .collect();
                let _ = write!(out, "(\"{command}\",pid={},fd={})", h.pid, h.fd);
            }
            out.push(')');
        }
        out.push('\n');
    }
    out
}

#[cfg(test)]
#[path = "table_tests.rs"]
mod tests;
