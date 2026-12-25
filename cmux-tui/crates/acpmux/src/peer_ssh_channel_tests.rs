//! How many ssh processes N streams to one host cost: before, one `ssh -W` each, alive for as
//! long as its stream; now one login (the master) and one `-O forward`, both done, whatever N is
//! and however often the streams reconnect.
//!
//! The fake ssh plays the master's side as real ssh does: `-f -N` logs in and leaves the
//! ControlPath behind; `-O forward -L SOCK:...` returns once a listener is bound at SOCK (this
//! test binds it, an echo, as the master would forward it); `-W` is `cat` for its whole stream.

use super::super::SshMux;
use crate::peer::Peer;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::sync::mpsc;

/// Streams to the one host at once (Leo's Mac held 63 `-W` clients across its hosts).
const STREAMS: usize = 8;

struct Fake {
    dir: tempfile::TempDir,
    log: PathBuf,
    program: PathBuf,
}

impl Fake {
    fn new() -> Self {
        // A short base: a socket path must fit `SOCKET_PATH_MAX` on every host's TMPDIR.
        let dir = tempfile::Builder::new().prefix("sc").tempdir_in("/tmp").unwrap();
        let log = dir.path().join("log");
        let program = dir.path().join("ssh");
        let script = format!(
            r#"#!/bin/sh
log='{log}'
cp=''; kind=read; fwd=''; prev=''
for a in "$@"; do
  case "$a" in
    -W) kind=tunnel ;;
    -f) kind=login ;;
    forward) [ "$prev" = "-O" ] && kind=forward ;;
  esac
  [ "$prev" = "-S" ] && cp="$a"
  [ "$prev" = "-L" ] && fwd="${{a%%:127.0.0.1:*}}"
  prev="$a"
done
case "$kind" in
  login) echo login >> "$log"; : > "$cp"; exit 0 ;;
  forward)
    echo "forward $fwd" >> "$log"
    i=0; while [ ! -S "$fwd" ] && [ $i -lt 250 ]; do sleep 0.02; i=$((i+1)); done
    exit 0 ;;
  tunnel)
    # The first `-W` to a host logs in and becomes its master, as real ssh's does.
    if [ -n "$cp" ] && [ ! -e "$cp" ]; then sleep 0.3; echo login >> "$log"; : > "$cp"; fi
    echo tunnel >> "$log"; exec cat ;;
esac
echo read >> "$log"
"#,
            log = log.display()
        );
        std::fs::write(&program, script).unwrap();
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&program, std::fs::Permissions::from_mode(0o755)).unwrap();
        Self { dir, log, program }
    }

    fn mux(&self, channels: bool) -> SshMux {
        SshMux {
            program: self.program.clone().into(),
            channels,
            ..SshMux::for_home(self.dir.path())
        }
    }

    fn peer(&self, name: &str, mux: SshMux) -> Arc<Peer> {
        let (tx, _notices) = mpsc::channel(64);
        let peer = Peer::new(name, "ssh://box-n", None, None, tx);
        peer.ssh_mux_override.set(mux).unwrap();
        peer
    }

    fn lines(&self, kind: &str) -> usize {
        let log = std::fs::read_to_string(&self.log).unwrap_or_default();
        log.lines().filter(|l| l.split(' ').next() == Some(kind)).count()
    }

    /// The master's side of each forward the fake is asked for: a listener at its socket that
    /// echoes every connection (the machine's port, as the master forwards to it).
    fn serve_forwards(&self) -> tokio::task::JoinHandle<()> {
        let log = self.log.clone();
        tokio::spawn(async move {
            let mut bound: Vec<PathBuf> = Vec::new();
            loop {
                let text = std::fs::read_to_string(&log).unwrap_or_default();
                for path in text.lines().filter_map(|l| l.strip_prefix("forward ")) {
                    let path = Path::new(path).to_path_buf();
                    if bound.contains(&path) {
                        continue;
                    }
                    let listener = tokio::net::UnixListener::bind(&path).unwrap();
                    bound.push(path);
                    tokio::spawn(async move {
                        while let Ok((mut conn, _)) = listener.accept().await {
                            tokio::spawn(async move {
                                let (mut r, mut w) = conn.split();
                                let _ = tokio::io::copy(&mut r, &mut w).await;
                            });
                        }
                    });
                }
                tokio::time::sleep(std::time::Duration::from_millis(10)).await;
            }
        })
    }
}

/// `STREAMS` streams to the one host at once, each held open, as the link and its path probes
/// hold theirs, with what carries each.
async fn open_all(peer: &Arc<Peer>) -> (Vec<super::Tunnel>, Vec<crate::peer::carriers::BoxDuplex>) {
    let opens = (0..STREAMS).map(|_| {
        let peer = peer.clone();
        async move { peer.spawn_tunnel().await.unwrap() }
    });
    let mut carriers = Vec::new();
    let mut streams = Vec::new();
    for (carrier, stream, _, _) in futures_util::future::join_all(opens).await {
        carriers.push(carrier.expect("a carrier"));
        streams.push(stream);
    }
    (carriers, streams)
}

async fn echoes(stream: &mut crate::peer::carriers::BoxDuplex) {
    stream.write_all(b"ping").await.unwrap();
    let mut back = [0u8; 4];
    tokio::time::timeout(std::time::Duration::from_secs(5), stream.read_exact(&mut back))
        .await
        .unwrap()
        .unwrap();
    assert_eq!(&back, b"ping");
}

#[tokio::test]
async fn n_streams_to_one_host_before_hold_one_ssh_each() {
    let fake = Fake::new();
    let peer = fake.peer("sc-before", fake.mux(false));
    let (carriers, mut streams) = open_all(&peer).await;
    // Every stream answers first: a spawned `-W` logs its line just before its `cat`, so the count
    // below reads all of them, not those that got that far by the time the last spawn returned.
    for stream in &mut streams {
        echoes(stream).await;
    }
    // Before: every stream is a live `ssh -W` process.
    assert_eq!(carriers.iter().filter(|c| c.is_process()).count(), STREAMS);
    assert_eq!(fake.lines("tunnel"), STREAMS);
}

#[tokio::test]
async fn n_streams_to_one_host_ride_its_master_with_no_ssh_each() {
    let fake = Fake::new();
    let _master = fake.serve_forwards();
    let peer = fake.peer("sc-after", fake.mux(true));
    for round in 0..3 {
        let (carriers, mut streams) = open_all(&peer).await;
        for stream in &mut streams {
            echoes(stream).await;
        }
        // Now: no stream holds an ssh process, in the first round or any reconnect after it.
        assert_eq!(carriers.iter().filter(|c| c.is_process()).count(), 0, "round {round}");
        drop((carriers, streams));
    }
    // One login (the master, backgrounded under its ControlPersist) and one forward for every
    // stream of every round; no `-W` at all.
    assert_eq!((fake.lines("login"), fake.lines("forward"), fake.lines("tunnel")), (1, 1, 0));

    // The next daemon (a restart) finds the master and its forward: no ssh spawn at all.
    let next = fake.peer("sc-after-next", fake.mux(true));
    let (carriers, mut streams) = open_all(&next).await;
    echoes(&mut streams[0]).await;
    assert_eq!(carriers.iter().filter(|c| c.is_process()).count(), 0);
    assert_eq!((fake.lines("login"), fake.lines("forward"), fake.lines("tunnel")), (1, 1, 0));
}

#[tokio::test]
async fn a_forward_the_master_refuses_falls_back_to_w() {
    // No master side: the fake's forward binds nothing, so its socket never listens.
    let fake = Fake::new();
    let peer = fake.peer("sc-refused", fake.mux(true));
    let (carrier, mut stream, _, _) = peer.spawn_tunnel().await.unwrap();
    // Held: dropping it ends its `-W` process.
    let carrier = carrier.expect("a carrier");
    assert!(carrier.is_process());
    echoes(&mut stream).await;
    assert_eq!(fake.lines("tunnel"), 1);
}

#[tokio::test]
async fn a_channel_closed_before_its_first_byte_reads_as_a_refused_forward() {
    // The master accepted, could not reach the machine's port, and closed: as `-W`'s
    // "connect failed", so `open_ssh` reads the listener record again.
    for (sends, class) in [(false, Some(crate::peer::ssh_errors::FORWARD_REFUSED)), (true, None)] {
        let (ours, master) = tokio::net::UnixStream::pair().unwrap();
        let Some(super::Opened::Stream(_carrier, mut stream, errors)) = super::channel(ours) else {
            panic!("a channel");
        };
        let mut master = master;
        if sends {
            master.write_all(b"x").await.unwrap();
        }
        drop(master);
        let mut buf = [0u8; 8];
        let _ = stream.read(&mut buf).await;
        assert_eq!(errors.finish().await, class, "sends {sends}");
    }
}

#[tokio::test]
async fn a_write_to_a_channel_closed_before_its_first_byte_reads_as_a_refused_forward() {
    // The WebSocket upgrade is written before anything is read: a master that could not reach
    // the port fails that write (a broken pipe), and it must say "refused" as a read would.
    let (ours, master) = tokio::net::UnixStream::pair().unwrap();
    let Some(super::Opened::Stream(_carrier, mut stream, errors)) = super::channel(ours) else {
        panic!("a channel");
    };
    drop(master);
    let mut wrote = Ok(());
    for _ in 0..64 {
        wrote = stream.write_all(&[0u8; 4096]).await;
        if wrote.is_err() {
            break;
        }
    }
    assert!(wrote.is_err(), "a write to a closed channel fails");
    assert_eq!(errors.finish().await, Some(crate::peer::ssh_errors::FORWARD_REFUSED));
}
