use super::*;

fn health(mem_avail: u64, root_free: u64) -> GuestHealth {
    GuestHealth {
        mem_total_kib: 1_000_000,
        mem_available_kib: mem_avail,
        root_total_kib: 2_000_000,
        root_free_kib: root_free,
        oom_kills: 0,
    }
}

#[test]
fn the_console_names_an_oom_first() {
    let console = "[  12.3] Out of memory: Killed process 211 (python3) total-vm:4194304kB\n\
                       [  13.0] Kernel panic - not syncing: System is deadlocked on memory\n";
    assert_eq!(classify(Symptom::ProcessGone, console, None), LostReason::Oom);
    assert_eq!(
        classify(Symptom::Unresponsive, console, Some(&health(900_000, 1_000_000))),
        LostReason::Oom
    );
}

#[test]
fn a_full_disk_on_the_console_reads_as_disk_full() {
    let console = "EXT4-fs warning: ext4_da_write_begin: No space left on device\n";
    assert_eq!(classify(Symptom::Unresponsive, console, None), LostReason::DiskFull);
}

#[test]
fn the_last_ping_decides_when_the_console_is_quiet() {
    assert_eq!(
        classify(Symptom::Unresponsive, "", Some(&health(10_000, 1_000_000))),
        LostReason::Oom
    );
    assert_eq!(
        classify(Symptom::ProcessGone, "", Some(&health(500_000, 1_000))),
        LostReason::DiskFull
    );
}

#[test]
fn otherwise_what_the_watchdog_saw() {
    let ok = health(500_000, 1_000_000);
    assert_eq!(classify(Symptom::Unresponsive, "boot ok\n", Some(&ok)), LostReason::Wedged);
    assert_eq!(classify(Symptom::ProcessGone, "boot ok\n", None), LostReason::Crashed);
}

#[test]
fn an_old_oom_line_does_not_name_a_later_death() {
    let mut console = "Out of memory: Killed process 1\n".to_owned();
    console.push_str(&"x".repeat(20 * 1024));
    assert_eq!(classify_console(&console), None);
}

#[test]
fn the_message_tells_the_agent_what_to_do() {
    let lost = Lost::new("vm-a", Symptom::ProcessGone, "oom-kill:constraint=...\n", None, 7);
    assert_eq!(lost.reason, LostReason::Oom);
    assert!(lost.message.contains("vm-a ran out of memory"), "{}", lost.message);
    assert!(lost.message.contains("/v1/machines/vm-a/replace"), "{}", lost.message);
    assert!(lost.message.contains("twice the memory"), "{}", lost.message);
    let wedged = Lost::new("vm-b", Symptom::Unresponsive, "", None, 7);
    assert!(wedged.message.contains("stopped answering"), "{}", wedged.message);
    assert!(!wedged.message.contains("twice"), "{}", wedged.message);
}

#[test]
fn the_console_tail_is_bounded_and_char_safe() {
    let console = format!("{}é{}", "a".repeat(10_000), "b".repeat(CONSOLE_TAIL_BYTES - 1));
    let lost = Lost::new("vm", Symptom::ProcessGone, &console, None, 0);
    assert!(lost.console_tail.len() <= CONSOLE_TAIL_BYTES);
    assert!(lost.console_tail.ends_with('b'));
}

#[test]
fn exec_facts_explain_an_oom_kill_and_a_full_disk() {
    let f = ExecFacts::new(Some(9), true, false, b"");
    assert!(f.note.as_deref().unwrap().contains("ran out of memory"));
    let d =
        ExecFacts::new(None, false, false, b"dd: error writing '/fill': No space left on device\n");
    assert!(d.disk_full);
    assert!(ExecFacts::new(None, false, false, b"").is_empty());
    let wire = serde_json::to_string(&ExecFacts::default()).unwrap();
    assert_eq!(wire, "{}");
}
