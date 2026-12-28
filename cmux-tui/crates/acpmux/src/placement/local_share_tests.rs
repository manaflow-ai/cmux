use super::*;
use crate::placement::work_place::{self, Class, Machines, Policy, Reason};
use crate::placement::{Candidate, Work, command_shadow::Shape, place};

#[test]
fn clamp_takes_numbers_and_percent_strings_and_says_what_it_moved() {
    assert_eq!(clamp(&json!(50)).unwrap(), Clamped { percent: 50, note: None });
    assert_eq!(clamp(&json!("25%")).unwrap(), Clamped { percent: 25, note: None });
    assert_eq!(clamp(&json!(" 7 ")).unwrap(), Clamped { percent: 7, note: None });
    let low = clamp(&json!(0)).unwrap();
    assert_eq!(low.percent, 1);
    assert_eq!(low.note.as_deref(), Some("autocloud.localShare is 1 to 99 percent; 0 became 1"));
    let high = clamp(&json!(150)).unwrap();
    assert_eq!(high.percent, 99);
    assert_eq!(
        high.note.as_deref(),
        Some("autocloud.localShare is 1 to 99 percent; 150 became 99")
    );
    assert_eq!(clamp(&json!(-3)).unwrap().percent, 1);
    let frac = clamp(&json!(33.6)).unwrap();
    assert_eq!(frac.percent, 34);
    assert_eq!(
        frac.note.as_deref(),
        Some("autocloud.localShare is a whole percent; 33.6 became 34")
    );
    assert!(clamp(&json!("lots")).unwrap_err().contains("1 to 99"));
    assert!(clamp(&json!(true)).is_err());
    assert!(clamp(&Value::Null).is_err());
}

#[test]
fn percent_in_reads_the_setting_and_defaults_to_half() {
    assert_eq!(percent_in(&json!({})), DEFAULT);
    assert_eq!(percent_in(&json!({"autocloud": {"localShare": 20}})), 20);
    assert_eq!(percent_in(&json!({"autocloud": {"localShare": 120}})), 99);
    assert_eq!(percent_in(&json!({"autocloud": {"localShare": "nope"}})), DEFAULT);
}

#[test]
fn usage_round_trips_through_the_health_block() {
    let u = Usage {
        percent: 30,
        used_cores: Some(1.5),
        used_ram_bytes: Some(4e9),
        live: 2,
        starting: 1,
    };
    let h = json!({"localShare": u.to_json()});
    assert_eq!(Usage::of_health(&h), Some(u));
    assert_eq!(Usage::of_health(&json!({})), None, "no block: AutoCloud off, nothing changes");
    assert_eq!(Usage::of_health(&json!({"localShare": {"percent": 250}})).unwrap().percent, 99);
}

const LANE: Lane = Lane { cores: 1.0, ram_gb: 2.0, disk_gb: 3.0 };

fn mac() -> Axes {
    Axes { cores: Some(10.0), ram_gb: Some(32.0), disk_gb: Some(1000.0) }
}

#[test]
fn starts_in_flight_count_one_lane_each_on_top_of_the_reading() {
    let base = Usage {
        percent: 20,
        used_cores: Some(0.5),
        used_ram_bytes: Some(1e9),
        ..Default::default()
    };
    // 20% of 10 cores is 2: 0.5 used leaves room for 1.5 lanes.
    let b = budget(&base, mac(), LANE, LANE);
    assert!(b.fits(), "{b:?}");
    assert!(b.measured);
    // One start in flight takes one more core: 0.5 left, no room.
    let b = budget(&Usage { starting: 1, ..base.clone() }, mac(), LANE, LANE);
    assert!(!b.fits(), "{b:?}");
    assert_eq!(b.tightest, Some("CPU"));
    assert!(b.refusal().unwrap().starts_with("over its AutoCloud share: CPU is the limit"));
}

#[test]
fn with_no_reading_the_live_count_is_the_model() {
    let u = Usage { percent: 50, live: 4, ..Default::default() };
    let b = budget(&u, mac(), LANE, LANE);
    assert!(!b.measured);
    assert_eq!(b.used.cores, Some(4.0));
    assert_eq!(b.used.ram_gb, Some(8.0));
    assert_eq!(b.used.disk_gb, Some(12.0));
    assert_eq!(b.room, Some(1.0));
    assert!(b.fits());
}

#[test]
fn no_capacity_reading_judges_nothing() {
    let u = Usage { percent: 1, live: 40, ..Default::default() };
    let b = budget(&u, Axes::default(), LANE, LANE);
    assert_eq!(b.room, None);
    assert!(b.fits());
}

#[test]
fn work_left_feeds_the_work_placer() {
    let u = Usage {
        percent: 50,
        used_cores: Some(1.0),
        used_ram_bytes: Some(4e9),
        ..Default::default()
    };
    let left = budget(&u, mac(), LANE, LANE).work_left().unwrap();
    assert!((left.cores - 4.0).abs() < 1e-9);
    assert!((left.mem_gib - 12e9 / GIB).abs() < 1e-9);
}

#[test]
fn placement_off_is_unchanged_and_on_refuses_this_machine_only() {
    let s = &scenarios()[1];
    let off = place(&[me(s, None)], None, Work::Agent);
    assert!(off["hosts"][0]["share"].is_null());
    assert_eq!(off["hosts"][0]["ok"], true, "{off:#}");
    let on = place(&[me(s, Some(10))], None, Work::Agent);
    let row = &on["hosts"][0];
    assert_eq!(row["ok"], false, "{on:#}");
    assert_eq!(row["load"], true, "a share refusal is a load refusal: Auto goes to the VM");
    assert!(row["refused"].as_str().unwrap().starts_with("over its AutoCloud share"), "{row:#}");
    assert_eq!(row["share"]["percent"], 10);
    assert_eq!(row["share"]["fits"], false);
    // A peer carrying the block is not judged by this machine's share.
    let mut peer = me(s, Some(10));
    peer.local = false;
    let v = place(&[peer], None, Work::Agent);
    assert!(v["hosts"][0]["share"].is_null(), "{v:#}");
}

// ---------------------------------------------------------------- the scenario table

/// The fixed Mac every scenario runs on: 10 cores, 32 GB RAM, 1 TB disk.
const CORES: f64 = 10.0;
const RAM_GB: f64 = 32.0;
const DISK_GB: f64 = 1000.0;

struct Scenario {
    name: &'static str,
    /// Live chats, and the cores and GB of RAM cmux and its agents use (measured).
    live: u64,
    used_cores: f64,
    used_ram_gb: f64,
    /// The machine's own 1-minute load and free RAM.
    load: f64,
    ram_free_gb: f64,
    /// The new work: a chat (an agent lane) or a build, and its work-placer shape.
    work: Work,
    need: Shape,
    cpu_s: Option<f64>,
}

fn scenarios() -> Vec<Scenario> {
    vec![
        Scenario {
            name: "1 idle chat, start a chat",
            live: 1,
            used_cores: 0.2,
            used_ram_gb: 0.6,
            load: 1.0,
            ram_free_gb: 20.0,
            work: Work::Agent,
            need: Shape { vcpu: 1.0, mem_gib: 2.0 },
            cpu_s: None,
        },
        Scenario {
            name: "3 chats + a cargo build, start a chat",
            live: 3,
            used_cores: 7.0,
            used_ram_gb: 9.0,
            load: 7.5,
            ram_free_gb: 14.0,
            work: Work::Agent,
            need: Shape { vcpu: 1.0, mem_gib: 2.0 },
            cpu_s: None,
        },
        Scenario {
            name: "1 chat starts a Chromium-size build",
            live: 1,
            used_cores: 1.0,
            used_ram_gb: 2.0,
            load: 1.5,
            ram_free_gb: 26.0,
            work: Work::Build,
            need: Shape { vcpu: 32.0, mem_gib: 64.0 },
            cpu_s: Some(40.0 * 3_600.0),
        },
    ]
}

fn health_of(s: &Scenario, share: Option<u8>) -> Value {
    let mut h = json!({
        "cpus": CORES, "load": [s.load, s.load, s.load],
        "ram": {"freeBytes": s.ram_free_gb * GB, "totalBytes": RAM_GB * GB},
        "swap": {"usedBytes": 0, "totalBytes": 8.0 * GB},
        "disk": {"freeBytes": 600.0 * GB, "totalBytes": DISK_GB * GB},
        "liveSessions": s.live,
        "pressure": {"ok": true, "over": [], "cores": CORES},
    });
    if let Some(percent) = share {
        let u = Usage {
            percent,
            used_cores: Some(s.used_cores),
            used_ram_bytes: Some(s.used_ram_gb * GB),
            live: s.live,
            starting: 0,
        };
        h["localShare"] = u.to_json();
    }
    h
}

fn me(s: &Scenario, share: Option<u8>) -> Candidate {
    Candidate {
        name: "this-mac".into(),
        local: true,
        health: health_of(s, share),
        health_at: None,
        via_hub: false,
        unreachable: None,
    }
}

/// Auto's chat placement: "here" when placement gives this Mac room, else "AutoCloud VM"
/// (`place_mode::local_of` sees it busy), with the verdict's reason.
fn chat_place(s: &Scenario, share: Option<u8>) -> (String, String) {
    let v = place(&[me(s, share)], None, s.work);
    match crate::place_mode::local_of(&v).busy {
        None => ("here".into(), v["hosts"][0]["why"].as_str().unwrap_or_default().to_owned()),
        Some(why) => ("AutoCloud VM".into(), why),
    }
}

/// The work placer's verdict for the scenario's work (`work_place::decide`).
fn work_place_of(s: &Scenario, share: Option<u8>) -> Reason {
    let share_left = share.and_then(|p| {
        let h = health_of(s, Some(p));
        let u = Usage::of_health(&h).unwrap();
        budget(&u, Axes::capacity_of(&h), LANE, LANE).work_left()
    });
    let host = work_place::Host {
        ncpu: CORES,
        busy_cores: s.load,
        psi_cpu_some10: None,
        mem_available_gib: s.ram_free_gb,
        sleeping: false,
        on_battery: false,
        battery_percent: None,
        person_cpu_share: 0.0,
        person_heavy: false,
        share_left,
    };
    let work = work_place::Work {
        class: Class::Other,
        local_s: None,
        need: Some(s.need),
        cpu_s: s.cpu_s,
        listens: false,
    };
    work_place::decide(&work, &host, &Machines { work_vm: None, pinned: None }, &Policy::default())
        .reason
}

/// The before/after table the PR carries: run with
/// `cargo test -p acpmux local_share::tests::scenario_table -- --nocapture`.
#[test]
fn scenario_table() {
    let columns: [(&str, Option<u8>); 4] =
        [("before (AutoCloud off)", None), ("10%", Some(10)), ("50%", Some(50)), ("90%", Some(90))];
    let mut out = String::from("On a fixed Mac: 10 cores, 32 GB RAM, 1 TB disk.\n\n| Scenario | ");
    out.push_str(&columns.map(|c| c.0).join(" | "));
    out.push_str(" |\n|---|---|---|---|---|\n");
    let mut cells = Vec::new();
    for s in scenarios() {
        let row: Vec<(String, Reason)> = columns
            .iter()
            .map(|(_, share)| (chat_place(&s, *share).0, work_place_of(&s, *share)))
            .collect();
        out.push_str(&format!("| {} | ", s.name));
        out.push_str(
            &row.iter()
                .map(|(place, reason)| format!("{place} (work placer: {reason:?})"))
                .collect::<Vec<_>>()
                .join(" | "),
        );
        out.push_str(" |\n");
        cells.push(row);
    }
    out.push_str("\nWhy, at each share:\n\n");
    for s in scenarios() {
        for (label, share) in columns.iter().skip(1) {
            out.push_str(&format!("- {} at {label}: {}\n", s.name, chat_place(&s, *share).1));
        }
    }
    println!("{out}");
    let place = |r: usize, c: usize| cells[r][c].0.as_str();
    let why = |r: usize, c: usize| cells[r][c].1;
    // Before: everything that fits here starts here, as today.
    assert_eq!([place(0, 0), place(1, 0), place(2, 0)], ["here"; 3]);
    // 1 idle chat: 10% is 1 core, 0.2 used, so a new lane does not fit; 50% and 90% do.
    assert_eq!([place(0, 1), place(0, 2), place(0, 3)], ["AutoCloud VM", "here", "here"]);
    assert_eq!(why(0, 1), Reason::ShareFull);
    assert_eq!(why(0, 2), Reason::Fits);
    // 3 chats and a build use 7 cores: over 10% and 50%, under 90%.
    assert_eq!([place(1, 1), place(1, 2), place(1, 3)], ["AutoCloud VM", "AutoCloud VM", "here"]);
    // A Chromium-size build: placement turns a build away below the share of its 4 cores and
    // 11 GB; the work placer sends it off the computer at every share, as before (huge).
    assert_eq!([place(2, 1), place(2, 2), place(2, 3)], ["AutoCloud VM", "here", "here"]);
    assert!((0..4).all(|c| why(2, c) == Reason::Huge));
}
