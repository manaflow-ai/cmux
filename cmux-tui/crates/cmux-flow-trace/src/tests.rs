use super::*;

fn shared() -> std::sync::Arc<Shared> {
    std::sync::Arc::new(Shared {
        ring: Ring::new(),
        dropped: AtomicU64::new(0),
        nudged: AtomicBool::new(false),
        asleep: AtomicBool::new(false),
        written: Mutex::new(0),
        written_changed: Condvar::new(),
        drains: AtomicU64::new(0),
    })
}

/// A writer thread on its own ring, writing to /dev/null. It never ends: the test process ends it.
fn writer(shared: &std::sync::Arc<Shared>) -> Sink {
    let file = std::fs::OpenOptions::new().write(true).open("/dev/null").unwrap();
    let drained = shared.clone();
    let thread = std::thread::spawn(move || write_records(file, &drained));
    Sink { shared: shared.clone(), writer: thread.thread().clone() }
}

fn plain(flow: u64) -> Record {
    Record { name: "x", flow, terminal: [0; TERMINAL_BYTES], terminal_len: 0, tid: 0, t_ns: 0 }
}

/// A producer preempted between its claim of a slot (the compare-and-swap on `tail`) and its publish leaves
/// `waiting()` above 0 with nothing to pop. The writer looped with no park while `waiting()` was above 0, so it
/// spun a core until that producer ran again, and for good if it never did.
#[cfg(unix)]
#[test]
fn a_claimed_slot_not_yet_published_does_not_spin_the_writer() {
    let shared = shared();
    shared.ring.tail.fetch_add(1, Ordering::Relaxed); // a claim whose producer never publishes
    let _sink = writer(&shared);
    std::thread::sleep(Duration::from_millis(300));
    let drains = shared.drains.load(Ordering::Relaxed);
    assert!(
        drains <= 12,
        "the writer looped {drains} times in 300 ms over an unpublished slot (timed drains: 6)"
    );
}

/// Tracing on but idle: the writer drained every 50 ms for good, 20 wakeups a second in every traced process
/// with nothing to write. After a second with no records it sleeps until a hop wakes it, and that hop's record
/// still reaches the file at once.
#[cfg(unix)]
#[test]
fn an_idle_writer_sleeps_until_a_hop_wakes_it() {
    let shared = shared();
    let sink = writer(&shared);
    std::thread::sleep(IDLE_BEFORE_SLEEP + Duration::from_millis(300));
    let asleep = shared.drains.load(Ordering::Relaxed);
    std::thread::sleep(Duration::from_millis(500));
    let later = shared.drains.load(Ordering::Relaxed);
    assert_eq!(later, asleep, "an idle writer woke {} times in 500 ms", later - asleep);

    push(&sink, plain(1));
    let deadline = std::time::Instant::now() + DRAIN_INTERVAL / 2;
    let mut written = shared.written.lock().unwrap();
    while *written < 1 && std::time::Instant::now() < deadline {
        written = shared.written_changed.wait_timeout(written, Duration::from_millis(5)).unwrap().0;
    }
    assert_eq!(
        *written, 1,
        "the hop after a sleep did not wake the writer within half a drain interval"
    );
}

#[test]
fn hex_matches_the_daemon_terminal_id() {
    assert_eq!(hex(&[0x00, 0x0f, 0xa5, 0xff]), "000fa5ff");
}

#[test]
fn json_safe_keeps_ids_and_drops_the_rest() {
    assert_eq!(json_safe("ab12.x_y-z"), "ab12.x_y-z");
    assert_eq!(json_safe("a\"b\\c\nd"), "abcd");
}

#[test]
fn the_clock_moves_forward() {
    let first = now_ns();
    let second = now_ns();
    assert!(first > 0 && second >= first);
}

#[test]
fn the_ring_keeps_order_and_refuses_when_full() {
    let ring = Ring::new();
    let record = |flow| Record {
        name: "x",
        flow,
        terminal: [0; TERMINAL_BYTES],
        terminal_len: 0,
        tid: 0,
        t_ns: 0,
    };
    for flow in 0..RING_SLOTS as u64 {
        assert!(ring.push(record(flow)));
    }
    assert!(!ring.push(record(u64::MAX)), "a full ring took a record");
    assert_eq!(ring.pop().map(|r| r.flow), Some(0));
    assert!(ring.push(record(7)), "a freed slot was not reused");
    let mut last = 0;
    while let Some(r) = ring.pop() {
        last = r.flow;
    }
    assert_eq!(last, 7);
    assert_eq!(ring.waiting(), 0);
}

/// A hop that stopped between its claim of a flight slot and its publish (a thread that panicked or was
/// preempted mid-hop) leaves the slot mid-write. The recorder has no lock: a dump on another thread returns at
/// once, skips that one slot and keeps every other hop.
#[test]
fn a_dump_while_a_slot_is_mid_write_returns_and_skips_only_that_slot() {
    hop("flight.held.before", 11, "aa");
    let (held, old) = flight::hold_next_slot();
    for flow in 0..8 {
        hop("flight.held.after", flow, "bb");
    }
    let (done, wait) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        let mut out = [RecentEvent::EMPTY; RECENT_EVENTS];
        let count = dump_recent(&mut out, None);
        let _ = done.send(out[..count].to_vec());
    });
    let events = wait
        .recv_timeout(Duration::from_secs(5))
        .expect("dump_recent returned while a slot was held");
    assert!(events.iter().any(|event| event.name == "flight.held.before" && event.flow == 11));
    let after: Vec<u64> = events
        .iter()
        .filter(|event| event.name == "flight.held.after")
        .map(|event| event.flow)
        .collect();
    assert_eq!(after, (0..8).collect::<Vec<_>>(), "oldest first, every hop after the held slot");
    // Release the slot as the stopped hop would have.
    held.store(old, Ordering::Relaxed);
}

#[test]
fn format_record_line_matches_writeln_exactly() {
    let mut record = Record {
        name: "daemon.send\"bad\\name\n",
        flow: 987_654_321_012,
        terminal: [0; TERMINAL_BYTES],
        terminal_len: 10,
        tid: 42_000,
        t_ns: 1_234_567_890_123,
    };
    record.terminal[..10].copy_from_slice(b"00ff\"a\nb99");
    let pid = 7777u32;
    let pid_mid = format!("\",\"pid\":{pid},\"tid\":");
    let mut line = Vec::new();
    format_record_line(&mut line, &record, pid_mid.as_bytes());
    let expected = format!(
        "{{\"hop\":\"{}\",\"flow\":{},\"terminal\":\"{}\",\"pid\":{},\"tid\":{},\"t_ns\":{}}}\n",
        json_safe(record.name),
        record.flow,
        json_safe(std::str::from_utf8(&record.terminal[..10]).unwrap()),
        pid,
        record.tid,
        record.t_ns,
    );
    assert_eq!(std::str::from_utf8(&line).unwrap(), expected);
}

#[test]
fn recent_event_write_json_handles_safe_unsafe_and_rounding() {
    let mut out = String::new();
    let mut ev = RecentEvent::EMPTY;
    ev.name = "host.pty\"write";
    ev.flow = u64::MAX;
    ev.tid = 12345;
    ev.age_ns = 1_234_567;
    ev.write_json(&mut out).unwrap();
    assert_eq!(
        out,
        format!(
            "{{\"hop\":\"host.ptywrite\",\"flow\":{},\"terminal\":\"\",\"tid\":12345,\"ago_ms\":1.235}}",
            u64::MAX
        )
    );

    // Zero and exact boundary ages.
    out.clear();
    ev.name = "a.b_c-9";
    ev.flow = 0;
    ev.age_ns = 0;
    ev.write_json(&mut out).unwrap();
    assert_eq!(
        out,
        "{\"hop\":\"a.b_c-9\",\"flow\":0,\"terminal\":\"\",\"tid\":12345,\"ago_ms\":0.000}"
    );

    out.clear();
    ev.age_ns = 1_000_000;
    ev.write_json(&mut out).unwrap();
    assert!(out.ends_with("\"ago_ms\":1.000}"), "{out}");
}

#[test]
fn hex_matches_all_byte_values() {
    let all: Vec<u8> = (0u8..=255).collect();
    let expected: String = all.iter().map(|b| format!("{b:02x}")).collect();
    assert_eq!(hex(&all), expected);
}
