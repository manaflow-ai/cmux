//! The connect split reads the dial's own lines: the hold is the machine, the rest is the link.

use super::{Split, of, read_since};

fn line(machine: &str, phase: &str, outcome: &str, steps: [u64; 5]) -> String {
    let [ticket, relay, parked, handshake, mux] = steps;
    let total: u64 = steps.iter().sum();
    format!(
        "carrier.phases machine={machine} phase={phase} carrier=relay:0 outcome={outcome} ticket_ms={ticket} relay_ms={relay} parked_ms={parked} handshake_ms={handshake} mux_ms={mux} lanes=3 ms={total} net=wifi region=relay.example\n"
    )
}

/// The start of 2026-12-01 whose link step read 76 s: seven dials, each held about 10 s for a
/// machine whose daemon had not registered, and 0.6 s of link in the one that connected.
fn slow_start() -> String {
    let held = [
        ("connect", [485, 313, 9_809]),
        ("reconnect", [32, 107, 10_014]),
        ("reconnect", [95, 406, 9_690]),
        ("reconnect", [63, 227, 9_868]),
        ("reconnect", [86, 69, 10_106]),
        ("reconnect", [33, 74, 10_021]),
    ];
    let mut log = String::new();
    for (phase, [ticket, relay, parked]) in held {
        log.push_str(&format!(
            "cloud.connect route=carrier machine=vm_a phase={phase} outcome=parked_timeout ms=10000 detail=timeout\n"
        ));
        log.push_str(&line("vm_a", phase, "parked_timeout", [ticket, relay, parked, 0, 0]));
    }
    log.push_str(&line("vm_a", "reconnect", "ok", [46, 84, 9_878, 341, 144]));
    log
}

#[test]
fn a_wait_for_the_machine_is_not_the_links_time() {
    let split = of(&slow_start(), "vm_a").expect("the machine's attempts");
    assert_eq!(split.attempts, 7);
    // 69.4 s of the 71.9 s the dials ran was the relay's hold: the machine, not the link.
    assert_eq!(split.machine_wait_ms, 69_386);
    assert_eq!(split.link_ms, 2_605);
    assert_eq!(split.joined_ms, Some(485));
    assert_eq!(
        split.json(),
        serde_json::json!({"attempts": 7, "machine_wait_ms": 69_386, "link_ms": 2_605, "connected": true})
    );
}

#[test]
fn a_machine_that_is_up_has_no_wait_to_speak_of() {
    let log = line("vm_b", "connect", "ok", [220, 130, 41, 618, 106]);
    assert_eq!(
        of(&log, "vm_b"),
        Some(Split { attempts: 1, machine_wait_ms: 41, link_ms: 1_074, joined_ms: Some(724) })
    );
}

#[test]
fn only_the_named_machines_dials_count_and_only_to_the_first_that_connected() {
    let mut log = line("vm_other", "connect", "parked_timeout", [10, 10, 9_000, 0, 0]);
    log.push_str(&line("vm_c", "connect", "ok", [100, 100, 50, 300, 50]));
    // A stream on the held session is no dial, and a later reconnect is another connect.
    log.push_str(&line("vm_c", "stream", "ok", [0, 0, 0, 0, 7_000]));
    log.push_str(&line("vm_c", "reconnect", "ok", [900, 900, 900, 900, 900]));
    assert_eq!(
        of(&log, "vm_c"),
        Some(Split { attempts: 1, machine_wait_ms: 50, link_ms: 550, joined_ms: Some(350) })
    );
    assert_eq!(of(&log, "vm_none"), None);
}

#[test]
fn dials_that_never_connected_say_so() {
    let log = line("vm_d", "connect", "parked_timeout", [10, 20, 10_000, 0, 0]);
    let split = of(&log, "vm_d").expect("its attempt");
    assert_eq!(split.joined_ms, None);
    assert_eq!(split.json()["connected"], false);
}

#[test]
fn a_start_reads_only_what_the_log_gained_since_it_began() {
    let dir = tempfile::tempdir().expect("a temp dir");
    let path = dir.path().join("connect.log");
    let before = line("vm_e", "connect", "parked_timeout", [1, 1, 9_000, 0, 0]);
    let after = line("vm_e", "connect", "ok", [100, 100, 20, 300, 50]);
    std::fs::write(&path, format!("{before}{after}")).expect("the log");
    let mark = before.len() as u64;
    assert_eq!(
        of(&read_since(&path, mark), "vm_e"),
        Some(Split { attempts: 1, machine_wait_ms: 20, link_ms: 550, joined_ms: Some(350) })
    );
    // A log moved aside and started again is smaller than the mark: all of it is the start's.
    std::fs::write(&path, &after).expect("the new log");
    assert_eq!(of(&read_since(&path, mark + 10_000), "vm_e").map(|s| s.attempts), Some(1));
    assert_eq!(read_since(&dir.path().join("none.log"), 0), "");
}
