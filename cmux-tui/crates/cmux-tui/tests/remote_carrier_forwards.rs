//! Forwards on resumable tunnel streams (`tunnel-resume-v1`) at the app's boundary: the link's
//! local socket, as `remote_carrier_resume.rs` runs it (its carrier relay, its servers).
//!
//! - The session daemon decides each host as `loopback-open` decides it: a host that is not
//!   loopback rides a tunnel stream for a connection that declared `remote-egress-v1`, and is
//!   refused for one that did not; a name longer than a host name is refused whole.
//! - A forward nobody reads stalls alone: one of many tiny messages, or many of large ones,
//!   never resets another forward or the terminal, and every byte arrives once its reader
//!   reads again.

#![cfg(unix)]

use std::io::Write;
use std::net::{IpAddr, TcpListener, UdpSocket};
use std::sync::Arc;
use std::time::{Duration, Instant};

use serde_json::json;
use sha2::{Digest, Sha256};

use crate::remote_carrier_resume::{
    Conn, Ends, Forward, LOOPBACK_CAPABILITY, MAC_WINDOW, Mode, Remote, WAIT, expected_digest,
    find, http_server, http_server_on, link, read_head, send_keys, terminal,
};

const EGRESS_CAPABILITY: &str = "remote-egress-v1";

/// How long a stalled forward is watched for a reset before its reader reads again.
const STALL: Duration = Duration::from_secs(10);

fn forwards(remote: &Remote, capabilities: &[&str]) -> Arc<Conn> {
    let conn = Conn::connect(&remote.socket);
    conn.request(json!({
        "cmd": "set-client-info", "name": "carrier-forwards", "kind": "loopback-forward",
        "capabilities": capabilities,
    }));
    conn
}

/// Opens a forward to `host:port`; its open reply, success or not.
fn open(conn: &Arc<Conn>, id: u64, host: &str, port: u16) -> Result<Forward, serde_json::Value> {
    let opened = conn.call(json!({
        "cmd": "loopback-open", "stream": id, "host": host, "port": port, "window": MAC_WINDOW,
    }));
    if opened["ok"] != true {
        return Err(opened);
    }
    let data = &opened["data"];
    Ok(Forward {
        conn: conn.clone(),
        id,
        send_credit: data["window"].as_u64().unwrap_or(0) as usize,
        to_grant: 0,
        tunnel: data["tunnel"] == true,
    })
}

/// Everything the forward receives until its end.
fn read_to_end(forward: &mut Forward) -> Result<Vec<u8>, String> {
    let mut received = Vec::new();
    loop {
        let chunks = forward.read(WAIT)?;
        if chunks.is_empty() {
            return Ok(received);
        }
        received.extend(chunks.into_iter().flat_map(|(_, bytes)| bytes));
    }
}

/// The HTTP body of `GET /bytes/total` checks out.
fn body_ok(received: &[u8], total: usize) -> bool {
    let body = find(received, b"\r\n\r\n").map_or(&[][..], |end| &received[end + 4..]);
    let digest: [u8; 32] = Sha256::digest(body).into();
    body.len() == total && digest == expected_digest(total)
}

/// The first forward that closed with an error within `limit`, while nobody reads.
fn reset_within(conn: &Conn, limit: Duration) -> Option<(u64, String)> {
    conn.wait(limit, |inbox| {
        inbox.streams.iter().find_map(|(id, stream)| {
            stream.closed.as_ref().filter(|error| !error.is_empty()).map(|e| (*id, e.clone()))
        })
    })
}

/// A key typed now echoes: terminal output still flows.
fn terminal_echoes(term: &Arc<Conn>, surface: u64, key: u8) -> bool {
    let from = term.output_count();
    send_keys(term, surface, &[key]);
    let echoed = term.output_with(from, &[key], WAIT).is_some();
    send_keys(term, surface, b"\x15");
    echoed
}

/// An address of this machine that is not loopback (the route to a documentation address;
/// nothing is sent), or `None` on a machine with no route.
fn non_loopback_address() -> Option<IpAddr> {
    let socket = UdpSocket::bind("0.0.0.0:0").ok()?;
    socket.connect("192.0.2.1:9").ok()?;
    let ip = socket.local_addr().ok()?.ip();
    let link_local = matches!(ip, IpAddr::V4(v4) if v4.is_link_local());
    (!ip.is_loopback() && !ip.is_unspecified() && !link_local).then_some(ip)
}

/// A name of 254 characters whose first 253 are a valid name under `.localhost`.
fn overlong_localhost_name() -> String {
    let label = |length: usize| "a".repeat(length);
    let name = format!("{}.{}.{}.{}.localhost", label(63), label(63), label(63), label(51));
    assert_eq!(name.len(), 253);
    format!("{name}x")
}

#[test]
fn forward_hosts_are_decided_as_loopback_open_decides_them() {
    let http = http_server_on("0.0.0.0");
    let remote = Remote::start("hosts", "single", link(10), Ends::both(Mode::New));
    let plain = forwards(&remote, &[LOOPBACK_CAPABILITY]);

    // A name over 253 characters is refused whole, though its first 253 name localhost.
    let refused = open(&plain, 1, &overlong_localhost_name(), http).err();
    let code = refused.as_ref().map(|reply| reply["error_code"].clone());
    assert_eq!(code, Some(json!("loopback.denied-host")), "an overlong name: {refused:?}");

    let Some(ip) = non_loopback_address() else {
        eprintln!("this machine has no address but loopback: the remote-egress half is skipped");
        return;
    };
    let host = ip.to_string();
    // Not loopback, from a connection that did not declare remote-egress-v1: refused.
    let refused = open(&plain, 2, &host, http).err();
    let code = refused.as_ref().map(|reply| reply["error_code"].clone());
    assert_eq!(code, Some(json!("loopback.denied-host")), "egress undeclared: {refused:?}");

    // The same host for a connection that declared it: a tunnel stream, every byte once.
    let egress = forwards(&remote, &[LOOPBACK_CAPABILITY, EGRESS_CAPABILITY]);
    let total = 1 << 20;
    let mut forward = open(&egress, 1, &host, http)
        .unwrap_or_else(|reply| panic!("an egress forward to {host} was refused: {reply}"));
    assert!(forward.tunnel, "the egress forward did not take a tunnel stream");
    forward.write(format!("GET /bytes/{total} HTTP/1.1\r\nHost: x\r\n\r\n").as_bytes());
    let received = read_to_end(&mut forward).unwrap_or_else(|error| panic!("egress: {error}"));
    assert!(body_ok(&received, total), "egress download: {} bytes", received.len());
}

/// A server that writes `count` 16-byte messages, one write each, a little apart, so each
/// crosses the carrier as a frame of its own.
fn tiny_message_server(count: usize) -> u16 {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    std::thread::spawn(move || {
        let Some(Ok(mut socket)) = listener.incoming().next() else { return };
        let _ = socket.set_nodelay(true);
        read_head(&mut socket);
        for index in 0..count {
            if socket.write_all(format!("{index:015}\n").as_bytes()).is_err() {
                return;
            }
            // Pacing the source, not waiting on anything.
            std::thread::sleep(Duration::from_micros(40));
        }
    });
    port
}

#[test]
fn a_stalled_forward_of_tiny_messages_stalls_alone() {
    const COUNT: usize = 100_000;
    let server = tiny_message_server(COUNT);
    let remote = Remote::start("tiny", "single", link(10), Ends::both(Mode::New));
    let term = Conn::connect(&remote.socket);
    let surface = terminal(&term);
    let conn = forwards(&remote, &[LOOPBACK_CAPABILITY]);
    let mut forward = open(&conn, 1, "127.0.0.1", server)
        .unwrap_or_else(|reply| panic!("the forward was refused: {reply}"));
    assert!(forward.tunnel, "the forward did not take a tunnel stream");
    forward.write(b"GET / HTTP/1.1\r\nHost: x\r\n\r\n");

    // Nobody reads past the app's window: its messages wait, as one stream's.
    let started = Instant::now();
    let reset = reset_within(&conn, STALL);
    assert_eq!(reset, None, "the stalled forward was reset after {:?}", started.elapsed());
    assert!(terminal_echoes(&term, surface, b'q'), "the terminal stopped with a forward stalled");

    // Read again: every message once, in order.
    let received = read_to_end(&mut forward).unwrap_or_else(|error| panic!("{error}"));
    let expected: Vec<u8> =
        (0..COUNT).flat_map(|index| format!("{index:015}\n").into_bytes()).collect();
    assert_eq!(received.len(), expected.len(), "message bytes received");
    assert!(received == expected, "the messages arrived out of order or changed");
}

#[test]
fn many_stalled_forwards_never_reset_each_other_or_the_terminal() {
    // More forwards than the lanes' shared receive budget holds at one full window each.
    const FORWARDS: u64 = 14;
    const TOTAL: usize = 3_000_000;
    let http = http_server();
    let remote = Remote::start("stalled", "single", link(10), Ends::both(Mode::New));
    let term = Conn::connect(&remote.socket);
    let surface = terminal(&term);
    let conn = forwards(&remote, &[LOOPBACK_CAPABILITY]);
    let mut opened: Vec<Forward> = (1..=FORWARDS)
        .map(|id| {
            let mut forward = open(&conn, id, "127.0.0.1", http)
                .unwrap_or_else(|reply| panic!("forward {id} was refused: {reply}"));
            assert!(forward.tunnel, "forward {id} did not take a tunnel stream");
            forward.write(format!("GET /bytes/{TOTAL} HTTP/1.1\r\nHost: x\r\n\r\n").as_bytes());
            forward
        })
        .collect();

    // Every forward stalls with its window full.
    let reset = reset_within(&conn, STALL);
    assert_eq!(reset, None, "a stalled forward was reset");
    assert!(terminal_echoes(&term, surface, b'w'), "the terminal stopped with forwards stalled");

    for forward in &mut opened {
        let received = read_to_end(forward).unwrap_or_else(|error| panic!("{error}"));
        assert!(body_ok(&received, TOTAL), "forward {}: {} bytes", forward.id, received.len());
    }
}
