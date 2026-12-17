use super::*;

fn mac(cpu: f64, idle_s: u64) -> Host {
    Host {
        interactive: true,
        user_idle: Some(Duration::from_secs(idle_s)),
        cpu_pct: Some(cpu),
        cpus: 15,
        free_memory_pct: Some(60),
    }
}

/// Leo's Mac when the cache started its 4.37M-object fill (2026-12-10): every core busy,
/// last input 0 s ago. No heavy work starts.
#[test]
fn a_loaded_mac_in_use_starts_no_heavy_work() {
    let why = mac(97.0, 0).quiet().unwrap_err();
    assert!(why.contains("CPU 97% busy on 15 cores"), "{why}");
}

#[test]
fn a_mac_in_use_waits_even_when_its_load_is_low() {
    let why = mac(5.0, 30).quiet().unwrap_err();
    assert!(why.contains("in use"), "{why}");
}

#[test]
fn a_mac_left_alone_and_quiet_may_fill() {
    assert_eq!(mac(20.0, 11 * 60).quiet(), Ok(()));
}

#[test]
fn a_mac_left_alone_but_loaded_still_waits() {
    assert!(mac(80.0, 3600).quiet().is_err());
}

#[test]
fn a_server_is_never_gated_and_writes_bitmaps() {
    let busy_linux = Host {
        interactive: false,
        user_idle: None,
        cpu_pct: Some(99.0),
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
    assert_eq!(host.free_memory_pct.is_some(), cfg!(target_os = "macos"));
    assert_eq!(host.interactive, cfg!(target_os = "macos"));
}

#[test]
fn refresh_is_never_gated_when_the_gate_is_off() {
    assert!(Host::refresh(false).is_ok());
}

/// F2: a background refresh defers on a busy interactive host, and only there.
#[test]
fn a_refresh_defers_when_the_gate_is_on_the_host_is_a_mac_and_it_is_busy() {
    assert_eq!(Host::refresh_with(true, true, || true), Err("CPU or disk busy".to_string()));
    assert_eq!(Host::refresh_with(true, true, || false), Ok(()));
    assert_eq!(Host::refresh_with(false, true, || true), Ok(()), "gate off never defers");
    assert_eq!(Host::refresh_with(true, false, || true), Ok(()), "a server never defers");
}

#[test]
fn a_refresh_on_a_server_never_reads_the_cpu() {
    assert_eq!(Host::refresh_with(true, false, || panic!("read the CPU on a server")), Ok(()));
}
