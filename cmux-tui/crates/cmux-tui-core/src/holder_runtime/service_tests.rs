use std::os::fd::AsRawFd;
use std::os::unix::net::{UnixListener, UnixStream};
use std::time::Duration;

use cmux_holder::wire::{self, Frame, Kind, Out};

use super::*;

/// The next frame the link sent on `stream`; panics when it ends.
fn next_frame(stream: &UnixStream, reader: &mut wire::Reader, what: &str) -> Frame {
    loop {
        if let Some(frame) = reader.next_frame().unwrap() {
            return frame;
        }
        match reader.fill(stream.as_raw_fd()) {
            Ok(true) => {}
            other => panic!("the daemon sent no {what}: {other:?}"),
        }
    }
}

/// Answer a HELLO with a WELCOME listing `listed` (channel, terminal id).
fn welcome(stream: &UnixStream, reader: &mut wire::Reader, listed: &[(u32, [u8; 16])]) {
    let hello = next_frame(stream, reader, "HELLO");
    assert_eq!(hello.kind, Kind::Hello as u16);
    let fd = stream.as_raw_fd();
    let count = u32::try_from(listed.len()).unwrap();
    let payload = Out::default().u16(wire::VERSION).u32(count).0;
    wire::send_all(fd, &wire::encode(Kind::Welcome, 0, &payload), &[]).unwrap();
    for (chan, id) in listed {
        // Every LISTED passes its master: a stand-in, a pipe's end.
        let (master, _write_end) = io::pipe().unwrap();
        let entry = Out::default().i32(0).u64(0).u64(0).u8(0).bytes(id).0;
        let frame = wire::encode_with_fds(Kind::Listed, 0, *chan, &entry, 1);
        wire::send_all(fd, &frame, &[master.as_raw_fd()]).unwrap();
    }
}

/// Review 2 of pl-holder-11: a reconnect ends only the terminals this
/// daemon abandoned, never the other terminals the holder lists. Daemon
/// A's SPAWN of terminal `a` goes out and its link breaks before the
/// answer (as when another daemon B took the holder and A's SUPERSEDED
/// stayed behind queued output, so A sees a plain end and reconnects).
/// The holder then lists `a` (A's abandoned terminal) and two shells B
/// spawned. A's reconnect sends exactly one CLOSE, for `a`. Before, A
/// closed every listed terminal that was not in its `live` map: B's
/// shells too, and a terminal of A's own between its SPAWNED and its
/// `track`.
#[test]
fn a_reconnect_ends_only_the_terminals_this_daemon_abandoned() {
    let stamp = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |elapsed| elapsed.subsec_nanos());
    let dir = std::env::temp_dir().join(format!("chs-{}-{stamp}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let socket = dir.join("h.sock");
    let listener = UnixListener::bind(&socket).unwrap();
    let (a, b1, b2) = ([0xa1; 16], [0xb1; 16], [0xb2; 16]);
    let stand_in = std::thread::spawn(move || {
        let (first, _) = listener.accept().unwrap();
        first.set_read_timeout(Some(Duration::from_secs(20))).unwrap();
        let mut reader = wire::Reader::default();
        welcome(&first, &mut reader, &[]);
        let spawn = next_frame(&first, &mut reader, "SPAWN");
        assert_eq!((spawn.kind, spawn.chan), (Kind::Spawn as u16, 1));
        let attach = next_frame(&first, &mut reader, "ATTACH");
        assert_eq!((attach.kind, attach.chan), (Kind::Attach as u16, 1));
        // The link ends before the SPAWNED: a plain end, no SUPERSEDED.
        first.shutdown(std::net::Shutdown::Both).unwrap();
        drop(first);

        let (second, _) = listener.accept().unwrap();
        second.set_read_timeout(Some(Duration::from_secs(20))).unwrap();
        let mut reader = wire::Reader::default();
        welcome(&second, &mut reader, &[(1, a), (2, b1), (3, b2)]);
        let mut closed = Vec::new();
        loop {
            let frame = next_frame(&second, &mut reader, "the test's SIGNAL");
            match Kind::from_u16(frame.kind) {
                Some(Kind::Close) => closed.push(frame.chan),
                Some(Kind::Signal) if frame.chan == 999 => break,
                _ => {}
            }
        }
        (closed, second)
    });

    let service = Arc::new(HolderService::new(socket, [0x44; 32]));
    let request = SpawnRequest { id: a, argv: vec![b"/bin/sh".to_vec()], ..Default::default() };
    assert!(service.spawn(&request, b"").is_err(), "the link broke before the SPAWNED");
    // The holder-restart thread or this call reconnects; either way the
    // link comes back only after the reconnect's CLOSEs went out.
    let link = service.link().expect("the reconnect to the same holder");
    link.signal(999, 0).unwrap();
    let (closed, second) = stand_in.join().expect("the stand-in saw the test's SIGNAL");
    assert_eq!(closed, vec![1], "only A's abandoned terminal is closed, not B's shells");
    assert_eq!(
        *service.abandoned.lock().unwrap(),
        HashMap::from([(1, a)]),
        "a terminal the holder still lists stays abandoned until it is gone"
    );

    // No restart may launch a holder once the stand-in's link ends.
    service.superseded.store(true, Ordering::Release);
    drop(link);
    drop(service);
    drop(second);
    let _ = std::fs::remove_dir_all(&dir);
}

/// https://github.com/manaflow-ai/cmux/issues/86067: a restarted daemon re-attaching to a
/// terminal the holder lists gets its ring from the oldest byte. Through the real link,
/// everything up to where the holder listed it ends reads as replay (its queries are never
/// answered again); only what the holder sends past that end is live.
#[test]
fn a_reattach_reads_the_listed_ring_as_replay_and_later_output_as_live() {
    let stamp = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |elapsed| elapsed.subsec_nanos());
    let dir = std::env::temp_dir().join(format!("chr-{}-{stamp}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let socket = dir.join("h.sock");
    let listener = UnixListener::bind(&socket).unwrap();
    let id = [0xc1; 16];
    let ring: &[u8] = b"$ nvim\r\n\x1b[c\x1b[>q\x1b[14t";
    let end = ring.len() as u64;
    let stand_in = std::thread::spawn(move || {
        let (stream, _) = listener.accept().unwrap();
        stream.set_read_timeout(Some(Duration::from_secs(20))).unwrap();
        let mut reader = wire::Reader::default();
        let hello = next_frame(&stream, &mut reader, "HELLO");
        assert_eq!(hello.kind, Kind::Hello as u16);
        let fd = stream.as_raw_fd();
        let payload = Out::default().u16(wire::VERSION).u32(1).0;
        wire::send_all(fd, &wire::encode(Kind::Welcome, 0, &payload), &[]).unwrap();
        // Listed with its ring from offset 0 to `end`; the master is a stand-in.
        let (master, write_end) = io::pipe().unwrap();
        let entry = Out::default().i32(0).u64(0).u64(end).u8(0).bytes(&id).0;
        let frame = wire::encode_with_fds(Kind::Listed, 0, 1, &entry, 1);
        wire::send_all(fd, &frame, &[master.as_raw_fd()]).unwrap();
        let attach = next_frame(&stream, &mut reader, "ATTACH");
        assert_eq!((attach.kind, attach.chan), (Kind::Attach as u16, 1));
        // The ring, then output the shell wrote after the listing.
        let replayed: Vec<u8> =
            Out::default().u64(0).0.into_iter().chain(ring.iter().copied()).collect();
        wire::send_all(fd, &wire::encode(Kind::Data, 1, &replayed), &[]).unwrap();
        let live: Vec<u8> = Out::default().u64(end).0.into_iter().chain(*b"\x1b[5n").collect();
        wire::send_all(fd, &wire::encode(Kind::Data, 1, &live), &[]).unwrap();
        (stream, write_end)
    });

    let service = Arc::new(HolderService::new(socket, [0x45; 32]));
    let link = service.link().expect("the link to the stand-in");
    let terminal = service.reattach(&id).unwrap().expect("the holder lists the terminal");
    let mut buf = [0u8; 64];
    let mut replay = Vec::new();
    while replay.len() < ring.len() {
        let n = terminal.sink.read_for_test(&mut buf);
        assert!(n > 0 && terminal.sink.in_flight_replay(), "the listed ring reads as replay");
        replay.extend_from_slice(&buf[..n]);
        terminal.sink.confirm_parsed();
    }
    assert_eq!(replay, ring);
    let n = terminal.sink.read_for_test(&mut buf);
    assert_eq!(&buf[..n], b"\x1b[5n");
    assert!(!terminal.sink.in_flight_replay(), "past the listed end is live");

    let (stream, write_end) = stand_in.join().expect("the stand-in sent the ring");
    service.superseded.store(true, Ordering::Release);
    terminal.sink.detach();
    drop(link);
    drop(service);
    drop(stream);
    drop(write_end);
    let _ = std::fs::remove_dir_all(&dir);
}

/// A holder that takes every link and drops it at once (it answers the
/// HELLO, then closes) must not be relinked in a tight loop. Before,
/// each lost link started a new `holder-restart` thread that connected
/// again at once: thousands of connects, HELLOs and threads a second
/// for as long as the holder did that. Now link ends that come without
/// a healthy link between them wait longer each time.
#[test]
fn a_holder_that_drops_every_link_is_relinked_with_growing_waits() {
    let stamp = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |elapsed| elapsed.subsec_nanos());
    let dir = std::env::temp_dir().join(format!("chf-{}-{stamp}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let socket = dir.join("h.sock");
    let listener = UnixListener::bind(&socket).unwrap();
    let accepted = Arc::new(AtomicU32::new(0));
    let stop = Arc::new(AtomicBool::new(false));
    let stand_in = {
        let (accepted, stop) = (accepted.clone(), stop.clone());
        std::thread::spawn(move || {
            for stream in listener.incoming() {
                if stop.load(Ordering::Acquire) {
                    break;
                }
                let Ok(stream) = stream else { continue };
                accepted.fetch_add(1, Ordering::AcqRel);
                stream.set_read_timeout(Some(Duration::from_secs(20))).unwrap();
                welcome(&stream, &mut wire::Reader::default(), &[]);
                let _ = stream.shutdown(std::net::Shutdown::Both);
            }
        })
    };

    let service = Arc::new(HolderService::new(socket.clone(), [0x45; 32]));
    drop(service.link().expect("the first link"));
    std::thread::sleep(Duration::from_secs(1));
    let relinks = accepted.load(Ordering::Acquire);

    // Stop relinking before the stand-in stops answering: a connect that
    // fails would launch a real holder. A relink checks `superseded`
    // under `connecting` and holds it through its connect, so once this
    // takes the lock no relink can connect again.
    service.superseded.store(true, Ordering::Release);
    drop(service.connecting.lock().recover_poison());
    stop.store(true, Ordering::Release);
    drop(UnixStream::connect(&socket));
    stand_in.join().unwrap();
    drop(service);
    let _ = std::fs::remove_dir_all(&dir);

    assert!(relinks >= 3, "the daemon still relinks a dropped holder: {relinks}");
    assert!(relinks <= 20, "{relinks} links in 1 s to a holder that drops each one");
}

/// A shell that died with its holder (gone, or a zombie nobody reaped yet)
/// is gone; a running one is not.
#[test]
fn a_dead_or_zombie_shell_is_gone_and_a_running_one_is_not() {
    let mut child = std::process::Command::new("/bin/sh")
        .args(["-c", "exit 0"])
        .spawn()
        .expect("spawn a shell");
    let pid = i32::try_from(child.id()).expect("pid");
    // Not reaped yet: a zombie once it exits.
    let deadline = Instant::now() + Duration::from_secs(10);
    while !shell_gone(pid) {
        assert!(Instant::now() < deadline, "the exited shell never read as gone");
        std::thread::yield_now();
    }
    child.wait().expect("reap");
    assert!(shell_gone(pid), "a reaped shell is gone");
    assert!(!shell_gone(i32::try_from(std::process::id()).expect("pid")));
    assert!(!shell_gone(0));
}

/// A holder outlives every daemon that links it: after a restart or an
/// update its parent is launchd and the daemon that started it is gone.
/// Its `--owner` mark must not name that daemon's pid, or `ps` shows a live
/// holder that keeps every terminal of the session as an orphan of a dead
/// process, and ending it ends every terminal it keeps. The mark names the
/// app and tag, which a restart keeps:
/// the same for each daemon of the app, so a holder started by one daemon
/// carries the mark the next daemon would give it.
#[test]
fn a_holders_owner_mark_names_the_app_and_never_a_daemon_pid() {
    let [flag, holder] = launch::owner_args();
    assert_eq!(flag, "--owner");
    assert!(!holder.contains('@'), "the holder's mark names no daemon pid: {holder:?}");
    let (app, tag) = holder.split_once(':').expect("<bundle>:<tag>");
    assert!(!app.is_empty() && !tag.is_empty(), "{holder:?}");
    // The terminal hosts keep `<bundle>:<tag>@<daemon pid>`: the holder's mark
    // is the same app and tag, so `--owner <bundle>:` finds both.
    let [_, host] = crate::terminal_host_runtime::host_owner_args();
    assert_eq!(host, format!("{holder}@{}", std::process::id()));
}

/// Only a holder a test started leaves early; a person's gets no argument, so
/// it keeps its 30 s and a terminal opened again in that time finds it.
#[test]
fn only_a_tests_holder_gets_a_shorter_idle_exit() {
    assert!(super::launch::idle_exit_args(false).is_empty());
    assert_eq!(super::launch::idle_exit_args(true), ["--idle-exit-ms", "1000"]);
    assert_eq!(cmux_holder::holder::IDLE_EXIT, Duration::from_secs(30));
}
