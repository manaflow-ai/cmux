//! What woke the guest (`wake_sockets.rs`): the kernel's TCP table read at a resume.

use serde_json::json;

use super::session::Session;
use std::net::IpAddr;

use super::wake_sockets::{
    Owners, PeerRoles, WAKE_SOCKETS_MAX, WakeSocket, url_host, user_uid, wake_sockets,
    wake_sockets_named,
};
use super::wire::DaemonInfo;

const HEADER: &str = "  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode";

fn line(local: &str, remote: &str, st: &str, rx: &str) -> String {
    line_inode(local, remote, st, rx, 12345)
}

fn line_inode(local: &str, remote: &str, st: &str, rx: &str, inode: u64) -> String {
    line_owned(local, remote, st, rx, 1000, inode)
}

fn line_owned(local: &str, remote: &str, st: &str, rx: &str, uid: u32, inode: u64) -> String {
    format!(
        "   0: {local} {remote} {st} 00000000:{rx} 00:00000000 00000000  {uid}        0 {inode} 1 0000000000000000 20 4 30 10 -1"
    )
}

#[test]
fn a_peer_closed_pooled_connection_reads_close_wait_and_ports_only() {
    let v4 = [
        HEADER.to_string(),
        // Listening on 9001 (the carrier, say).
        line("00000000:2329", "00000000:0000", "0A", "00000000"),
        // Our HTTPS connection to the Cloud that the peer closed: CLOSE_WAIT.
        line("0A00020F:C350", "68107A0B:01BB", "08", "00000000"),
        // An idle established connection: not a waker.
        line("0A00020F:C351", "68107A0B:01BB", "01", "00000000"),
        // A client dialed in to 9001 and sent bytes nobody read yet.
        line("0A00020F:2329", "0A000001:D431", "01", "0000002A"),
    ]
    .join("\n");
    let got = wake_sockets(&[&v4, ""]);
    assert_eq!(
        got,
        vec![
            WakeSocket {
                state: "close_wait",
                local_port: 50000,
                remote_port: 443,
                unread: false,
                inbound: false,
                owner: "other",
                peer: "other",
            },
            WakeSocket {
                state: "established",
                local_port: 9001,
                remote_port: 54321,
                unread: true,
                inbound: true,
                owner: "other",
                peer: "other",
            },
        ]
    );
    let json = got[0].to_json().to_string();
    assert!(!json.contains("68107A0B") && !json.contains("104."), "never an address: {json}");
}

#[test]
fn tcp6_syn_recv_counts_and_bad_lines_do_not() {
    let v6 = [
        HEADER.to_string(),
        "garbage".to_string(),
        line(
            "00000000000000000000000001000000:0016",
            "0000000000000000FFFF00000A000001:E000",
            "03",
            "00000000",
        ),
    ]
    .join("\n");
    let got = wake_sockets(&["", &v6]);
    assert_eq!(got.len(), 1);
    assert_eq!(got[0].state, "syn_recv");
    assert_eq!((got[0].local_port, got[0].remote_port), (22, 57344));
}

#[test]
fn at_most_the_cap_close_wait_first() {
    let mut lines = vec![HEADER.to_string()];
    for i in 0..30u16 {
        lines.push(line(&format!("0A00020F:{:04X}", 40000 + i), "68107A0B:01BB", "01", "00000001"));
    }
    lines.push(line("0A00020F:C350", "68107A0B:01BB", "08", "00000000"));
    let got = wake_sockets(&[&lines.join("\n")]);
    assert_eq!(got.len(), WAKE_SOCKETS_MAX);
    assert_eq!(got[0].state, "close_wait");
}

#[test]
fn the_wake_block_carries_the_sockets_read_at_its_resume() {
    let mut s = Session::new(
        "vm_m0000000000000000001",
        DaemonInfo { version: "test".into(), capabilities: vec![] },
        3_600_000,
    );
    let sockets = json!([{"state": "close_wait", "local_port": 50000, "remote_port": 443, "unread": false, "inbound": false}]);
    s.resume_with_sockets(1_000, 1_790_000_000_000, Some(sockets.clone()));
    // The next resume ends this wake as a timeout; its block holds the sockets.
    s.resume_with_sockets(2_000, 1_790_000_001_000, None);
    let wake = s.reporter.wake().cloned().expect("the ended wake is queued for the report");
    assert_eq!(wake["sockets"], sockets);
    assert_eq!(wake["outcome"], "timeout");
}

#[test]
fn each_socket_names_its_owner_and_its_peers_role_never_its_address() {
    // 104.16.122.11 is the report endpoint, 10.0.0.1 the relay (the table holds addresses
    // little-endian per word, as the kernel writes them).
    let report: IpAddr = "104.16.122.11".parse().unwrap();
    let relay: IpAddr = "10.0.0.1".parse().unwrap();
    let v4 = [
        HEADER.to_string(),
        // cmux-host's own report connection (root, but its inode is this process's).
        line_owned("0F02000A:C350", "0B7A1068:01BB", "01", "00000010", 0, 101),
        // A cmux-user process (acpmux, say) on the relay.
        line_owned("0F02000A:C351", "0100000A:01BB", "01", "00000010", 999, 102),
        // Another root process (sshd, say).
        line_owned("0F02000A:C352", "0200000A:01BB", "08", "00000000", 0, 103),
    ]
    .join("\n");
    // The relay seen as a v4-mapped v6 peer still reads relay.
    let v6 = [
        HEADER.to_string(),
        line_inode(
            "00000000000000000000000001000000:C353",
            "0000000000000000FFFF00000100000A:01BB",
            "01",
            "00000001",
            104,
        ),
    ]
    .join("\n");
    let owners = Owners { own: vec![101], cmux_uid: Some(999) };
    let peers = PeerRoles { report: vec![report], relay: vec![relay] };
    let got = wake_sockets_named(&[&v4, &v6], &owners, &peers);
    let named: Vec<(&str, &str, &str)> = got.iter().map(|s| (s.state, s.owner, s.peer)).collect();
    assert_eq!(
        named,
        vec![
            ("close_wait", "root", "other"),
            ("established", "cmux-host", "report"),
            ("established", "cmux", "relay"),
            ("established", "other", "relay"),
        ]
    );
    for s in &got {
        let json = s.to_json().to_string();
        assert!(!json.contains("104.16") && !json.contains("10.0.0"), "never an address: {json}");
    }
}

#[test]
fn owners_are_kept_to_the_short_list() {
    let passwd = "root:x:0:0:root:/root:/bin/bash\ncmux:x:999:999::/home/cmux:/bin/bash\n";
    assert_eq!(user_uid(passwd, "cmux"), Some(999));
    assert_eq!(user_uid(passwd, "nobody"), None);
    let owners = Owners { own: vec![7], cmux_uid: Some(999) };
    assert_eq!(owners.name(7, Some(0)), "cmux-host");
    assert_eq!(owners.name(8, Some(999)), "cmux");
    assert_eq!(owners.name(8, Some(0)), "root");
    assert_eq!(owners.name(8, Some(1000)), "other");
    assert_eq!(owners.name(0, None), "other");
}

#[test]
fn hosts_come_from_report_and_relay_urls() {
    assert_eq!(url_host("https://platform.cmux.internal/v1/x"), Some("platform.cmux.internal"));
    assert_eq!(url_host("https://api.example:8443"), Some("api.example:8443"));
    assert_eq!(url_host("relay+do://relay.example"), Some("relay.example"));
    assert_eq!(url_host("nope"), None);
}
