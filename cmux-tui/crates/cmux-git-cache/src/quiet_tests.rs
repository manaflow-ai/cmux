use super::*;

fn mac(load: f64, idle_s: u64) -> Host {
    Host {
        interactive: true,
        user_idle: Some(Duration::from_secs(idle_s)),
        load1: Some(load),
        cpus: 15,
        free_memory_pct: Some(60),
    }
}

/// Leo's Mac when the cache started its 4.37M-object fill (2026-12-10): load 38.5 on 15 cores,
/// last input 0 s ago. No heavy work starts.
#[test]
fn a_loaded_mac_in_use_starts_no_heavy_work() {
    let why = mac(38.5, 0).quiet().unwrap_err();
    assert!(why.contains("load 38.5 on 15 cores"), "{why}");
}

#[test]
fn a_mac_in_use_waits_even_when_its_load_is_low() {
    let why = mac(1.0, 30).quiet().unwrap_err();
    assert!(why.contains("in use"), "{why}");
}

#[test]
fn a_mac_left_alone_and_quiet_may_fill() {
    assert_eq!(mac(3.0, 11 * 60).quiet(), Ok(()));
}

#[test]
fn a_mac_left_alone_but_loaded_still_waits() {
    assert!(mac(8.0, 3600).quiet().is_err());
}

#[test]
fn a_server_is_never_gated_and_writes_bitmaps() {
    let busy_linux = Host {
        interactive: false,
        user_idle: None,
        load1: Some(99.0),
        cpus: 4,
        free_memory_pct: Some(1),
    };
    assert_eq!(busy_linux.quiet(), Ok(()));
    assert!(busy_linux.bitmaps());
    assert!(!mac(0.0, 3600).bitmaps());
}

/// 2026-12-12: a 16 GB headless mini (no input for days) at load 5 on 12 cores, but 4 of 5 GB
/// into swap with the kernel's free-memory level at 11%. A whole-repository fill's `index-pack`
/// (3 GB footprint) started anyway and macOS suspended both cmux apps. It now waits.
#[test]
fn a_headless_mini_short_of_memory_starts_no_heavy_work() {
    let host = Host { free_memory_pct: Some(11), cpus: 12, ..mac(5.0, 3 * 86_400) };
    let why = host.quiet().unwrap_err();
    assert!(why.contains("short of memory (11% free"), "{why}");
    let roomy = Host { free_memory_pct: Some(MIN_FREE_MEMORY_PCT), ..host };
    assert_eq!(roomy.quiet(), Ok(()));
}

#[test]
fn hid_idle_time_parses_from_ioreg() {
    let out =
        "+-o IOHIDSystem  <class IOHIDSystem>\n    {\n      \"HIDIdleTime\" = 1700538291\n    }\n";
    assert_eq!(parse_hid_idle(out), Some(Duration::from_nanos(1_700_538_291)));
    assert_eq!(parse_hid_idle("nothing"), None);
}

#[tokio::test]
async fn this_host_reads() {
    let host = Host::now().await;
    assert!(host.cpus >= 1);
    assert!(host.load1.is_some());
    assert_eq!(host.free_memory_pct.is_some(), cfg!(target_os = "macos"));
    assert_eq!(host.interactive, cfg!(target_os = "macos"));
}

#[test]
fn refresh_yields_at_one_job_per_core() {
    assert!(check_refresh_load(None, 15).is_ok());
    assert!(check_refresh_load(Some(14.9), 15).is_ok());
    assert!(check_refresh_load(Some(15.0), 15).is_err());
    assert!(check_refresh_load(Some(49.0), 15).is_err());
    assert!(Host::refresh(false).is_ok());
}
