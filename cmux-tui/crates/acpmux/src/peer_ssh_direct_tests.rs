//! The in-process transport against a real sshd: N peers, each on a host alias of its own, cost no
//! ssh process at all, where the master path costs one per host (Leo's Mac, 22:05Z 11-29: 161).

use super::super::SshMux;
use super::*;
use crate::peer::Peer;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::sync::mpsc;

#[test]
fn a_plain_route_is_taken() {
    let text = "hostname 10.0.0.5\nport 2222\nuser leo\nidentityfile ~/.ssh/id_ed25519\n\
        identityfile /k/two\nproxycommand none\nuserknownhostsfile ~/.ssh/known_hosts /k/kh2\n\
        globalknownhostsfile /etc/ssh/ssh_known_hosts\nidentitiesonly yes\n\
        pubkeyauthentication true\naddressfamily any\ncanonicalizehostname false\n";
    let route = parse_route(text, Path::new("/home/l"), Some(Path::new("/a.sock"))).unwrap();
    assert_eq!(route.hostname, "10.0.0.5");
    assert_eq!(route.port, 2222);
    assert_eq!(route.user, "leo");
    assert_eq!(route.key_name, "10.0.0.5");
    assert_eq!(
        route.identity_files,
        [PathBuf::from("/home/l/.ssh/id_ed25519"), PathBuf::from("/k/two")]
    );
    assert_eq!(route.known_hosts.len(), 3);
    assert!(route.identities_only);
    assert_eq!(route.agent.as_deref(), Some(Path::new("/a.sock")));
}

#[test]
fn a_proxy_or_bastion_stays_with_openssh() {
    let base = "hostname h\nport 22\nuser u\n";
    for extra in [
        "proxycommand cmux-carrier pipe %h\n",
        "proxyjump bastion\n",
        "bindaddress 10.1.1.1\n",
        "canonicalizehostname yes\n",
        "addressfamily inet6\n",
    ] {
        let text = format!("{base}{extra}");
        assert_eq!(parse_route(&text, Path::new("/h"), None), None, "{extra}");
    }
}

#[test]
fn an_alias_names_the_known_hosts_entry_and_agent_none_is_no_agent() {
    let text = "hostname 1.2.3.4\nport 22\nuser u\nhostkeyalias box\nidentityagent none\n";
    let route = parse_route(text, Path::new("/h"), Some(Path::new("/a"))).unwrap();
    assert_eq!(route.key_name, "box");
    assert_eq!(route.agent, None);
}

/// Peers in the measurement (`P6R_PEERS` overrides; the brief's 200 by default).
fn peers_wanted() -> usize {
    std::env::var("P6R_PEERS").ok().and_then(|n| n.parse().ok()).unwrap_or(200)
}

struct Sshd {
    dir: tempfile::TempDir,
    child: std::process::Child,
    port: u16,
    /// A wrapper that runs ssh on the test's own config.
    program: PathBuf,
}

fn keygen(path: &Path) {
    let ok = std::process::Command::new("ssh-keygen")
        .args(["-q", "-t", "ed25519", "-N", "", "-f"])
        .arg(path)
        .status()
        .unwrap()
        .success();
    assert!(ok);
}

fn free_port() -> u16 {
    std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port()
}

impl Sshd {
    /// A real sshd on loopback, `hosts` aliases (h0..) in an ssh config that all reach it.
    fn start(hosts: usize) -> Option<Self> {
        let sshd =
            ["/usr/sbin/sshd", "/usr/bin/sshd"].into_iter().find(|p| Path::new(p).exists())?;
        let dir = tempfile::Builder::new().prefix("p6r").tempdir_in("/tmp").unwrap();
        let d = dir.path();
        keygen(&d.join("host"));
        keygen(&d.join("id"));
        std::fs::copy(d.join("id.pub"), d.join("authorized_keys")).unwrap();
        let port = free_port();
        let user = std::env::var("USER").unwrap_or_else(|_| "root".into());
        std::fs::write(
            d.join("sshd_config"),
            format!(
                "Port {port}\nListenAddress 127.0.0.1\nHostKey {d}/host\nPidFile {d}/pid\n\
                 AuthorizedKeysFile {d}/authorized_keys\nStrictModes no\nUsePAM no\n\
                 PasswordAuthentication no\nKbdInteractiveAuthentication no\n\
                 AllowTcpForwarding yes\nMaxStartups 2000\nMaxSessions 2000\n",
                d = d.display()
            ),
        )
        .unwrap();
        let host_pub = std::fs::read_to_string(d.join("host.pub")).unwrap();
        let host_pub = host_pub.split_whitespace().take(2).collect::<Vec<_>>().join(" ");
        std::fs::write(
            d.join("known_hosts"),
            format!("sshdtest {host_pub}\n[sshdtest]:{port} {host_pub}\n"),
        )
        .unwrap();
        let mut config = String::new();
        for i in 0..hosts {
            config.push_str(&format!("Host h{i}\n  HostName 127.0.0.1\n"));
        }
        config.push_str(&format!(
            "Host *\n  Port {port}\n  User {user}\n  IdentityFile {d}/id\n  IdentitiesOnly yes\n\
             IdentityAgent none\n  HostKeyAlias sshdtest\n  UserKnownHostsFile {d}/known_hosts\n\
             GlobalKnownHostsFile /dev/null\n  StrictHostKeyChecking yes\n  BatchMode yes\n",
            d = d.display()
        ));
        std::fs::write(d.join("ssh_config"), config).unwrap();
        let program = d.join("ssh");
        std::fs::write(
            &program,
            format!("#!/bin/sh\nexec ssh -F '{}' \"$@\"\n", d.join("ssh_config").display()),
        )
        .unwrap();
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&program, std::fs::Permissions::from_mode(0o755)).unwrap();
        let child = std::process::Command::new(sshd)
            .args(["-D", "-e", "-f"])
            .arg(d.join("sshd_config"))
            .stderr(std::fs::File::create(d.join("sshd.log")).unwrap())
            .spawn()
            .ok()?;
        for _ in 0..100 {
            if std::net::TcpStream::connect(("127.0.0.1", port)).is_ok() {
                return Some(Self { dir, child, port, program });
            }
            std::thread::sleep(std::time::Duration::from_millis(50));
        }
        None
    }

    fn mux(&self, direct: bool) -> SshMux {
        SshMux { program: self.program.clone().into(), direct, ..SshMux::for_home(self.dir.path()) }
    }

    /// ssh processes that run on this test's config (the masters and any `-W` client).
    fn ssh_processes(&self) -> usize {
        let config = self.dir.path().join("ssh_config");
        let needle = config.to_string_lossy().into_owned();
        let Ok(entries) = std::fs::read_dir("/proc") else { return 0 };
        entries
            .filter_map(Result::ok)
            .filter(|e| e.file_name().to_string_lossy().chars().all(|c| c.is_ascii_digit()))
            .filter_map(|e| std::fs::read(e.path().join("cmdline")).ok())
            .filter(|cmd| {
                let args: Vec<&[u8]> = cmd.split(|b| *b == 0).collect();
                args.first().is_some_and(|a| a.ends_with(b"ssh"))
                    && args.iter().any(|a| *a == needle.as_bytes())
            })
            .count()
    }
}

impl Sshd {
    /// End every ssh on this test's config (the masters a before-run left) and wait them out.
    fn end_masters(&self) {
        let _ = std::process::Command::new("pkill")
            .arg("-f")
            .arg(self.dir.path().join("ssh_config"))
            .status();
        for _ in 0..100 {
            if self.ssh_processes() == 0 {
                return;
            }
            std::thread::sleep(std::time::Duration::from_millis(50));
        }
    }
}

impl Drop for Sshd {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
        self.end_masters();
    }
}

/// An echo on loopback: the machine's daemon port the tunnels reach.
async fn echo() -> u16 {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    tokio::spawn(async move {
        while let Ok((mut conn, _)) = listener.accept().await {
            tokio::spawn(async move {
                let (mut r, mut w) = conn.split();
                let _ = tokio::io::copy(&mut r, &mut w).await;
            });
        }
    });
    port
}

fn peer(i: usize, echo: u16, mux: SshMux) -> Arc<Peer> {
    named(&format!("p{i}"), i, echo, mux)
}

fn named(name: &str, host: usize, echo: u16, mux: SshMux) -> Arc<Peer> {
    let (tx, notices) = mpsc::channel(64);
    std::mem::forget(notices);
    let peer = Peer::new(name, &format!("ssh://h{host}:{echo}"), None, None, tx);
    peer.ssh_mux_override.set(mux).unwrap();
    peer
}

/// Open each peer's tunnel, prove it carries bytes, and hold them all open.
async fn open_all(peers: &[Arc<Peer>]) -> Vec<crate::peer::carriers::BoxDuplex> {
    let opened = futures::future::join_all(peers.iter().map(|p| async move {
        let (mut stream, _, _) = p.open_tunnel().await.expect("tunnel");
        stream.write_all(b"ping").await.unwrap();
        let mut back = [0u8; 4];
        tokio::time::timeout(std::time::Duration::from_secs(30), stream.read_exact(&mut back))
            .await
            .expect("echo within 30s")
            .unwrap();
        assert_eq!(&back, b"ping");
        stream
    }))
    .await;
    opened
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_peer_reads_and_tunnels_over_one_in_process_connection() {
    let Some(sshd) = Sshd::start(2) else {
        eprintln!("no sshd here: skipped");
        return;
    };
    let echo = echo().await;
    let peers: Vec<_> = (0..2).map(|i| peer(i, echo, sshd.mux(true))).collect();
    let out = peers[0]
        .ssh_direct_exec("printf ok; exit 3", std::time::Duration::from_secs(20))
        .await
        .expect("in-process exec");
    assert_eq!(out.stdout, b"ok");
    assert!(!out.success);
    let streams = open_all(&peers).await;
    assert_eq!(sshd.ssh_processes(), 0, "no ssh process for any peer");
    drop(streams);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn an_unknown_host_key_goes_to_openssh_which_refuses_it() {
    let Some(sshd) = Sshd::start(1) else { return };
    std::fs::write(sshd.dir.path().join("known_hosts"), "").unwrap();
    let echo = echo().await;
    let p = peer(0, echo, sshd.mux(true));
    assert!(p.ssh_direct_exec("true", std::time::Duration::from_secs(10)).await.is_none());
    // OpenSSH (StrictHostKeyChecking yes) refuses it too: the `-W` fallback spawns, then ends
    // with the refusal, so no byte reaches the machine's port (the person sees ssh's error).
    if let Ok((mut stream, _, _)) = p.open_tunnel().await {
        let _ = stream.write_all(b"ping").await;
        let mut back = [0u8; 4];
        let read =
            tokio::time::timeout(std::time::Duration::from_secs(10), stream.read_exact(&mut back))
                .await
                .expect("ssh ends within 10s");
        assert!(read.is_err(), "no echo through a refused host key");
    }
    let _ = sshd.port;
}

/// Before→after at `P6R_PEERS` peers (200 by default), one host each, all tunnels held open.
/// Run: `P6R_PEERS=200 cargo test -p acpmux --lib peer_ssh_direct -- --ignored --nocapture`.
#[tokio::test(flavor = "multi_thread", worker_threads = 8)]
#[ignore = "starts a real sshd and N peers; the measurement, run on demand"]
async fn ssh_processes_at_n_peers_before_and_after() {
    let n = peers_wanted();
    let sshd = Sshd::start(n).expect("sshd");
    let echo = echo().await;

    let started = std::time::Instant::now();
    let before: Vec<_> = (0..n).map(|i| peer(i, echo, sshd.mux(false))).collect();
    let held = open_all(&before).await;
    let before_ms = started.elapsed().as_millis();
    let before_ssh = sshd.ssh_processes();
    drop(held);
    for p in &before {
        p.stop();
    }
    // Their masters outlive them by `ControlPersist` (a restarted daemon's reuse); end them, so
    // the after count is the after peers' own.
    sshd.end_masters();

    let started = std::time::Instant::now();
    // The same n hosts, as new peers.
    let after: Vec<_> = (0..n).map(|i| named(&format!("q{i}"), i, echo, sshd.mux(true))).collect();
    let held = open_all(&after).await;
    let after_ms = started.elapsed().as_millis();
    let after_ssh = sshd.ssh_processes();
    let conns = live_connections();
    println!(
        "P6R peers={n} before: ssh_processes={before_ssh} open_ms={before_ms} | \
         after: ssh_processes={after_ssh} in_process_connections={conns} open_ms={after_ms}"
    );
    assert_eq!(after_ssh, 0);
    drop(held);
}
