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
    [':', '.'].into_iter().find_map(|separator| {
        let (host, port) = field.rsplit_once(separator)?;
        if port.is_empty() || !port.bytes().all(|b| b.is_ascii_digit()) {
            return None;
        }
        let port: u16 = port.parse().ok().filter(|port| *port > 0)?;
        is_address(host).then_some(port)
    })
}

fn is_address(host: &str) -> bool {
    if host == "*" {
        return true;
    }
    // `[fd7a::1]%wg0`, `127.0.0.53%lo`, `fe80::1%lo0`: the scope is not
    // part of the address.
    let host = host.split_once('%').map_or(host, |(address, _)| address);
    let host = host.strip_prefix('[').and_then(|h| h.strip_suffix(']')).unwrap_or(host);
    host.parse::<Ipv4Addr>().is_ok() || host.parse::<Ipv6Addr>().is_ok()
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
