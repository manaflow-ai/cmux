use super::*;

fn mac(load: f64, idle_s: u64) -> Host {
    Host {
        interactive: true,
        user_idle: Some(Duration::from_secs(idle_s)),
        load1: Some(load),
        cpus: 15,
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
    let busy_linux = Host { interactive: false, user_idle: None, load1: Some(99.0), cpus: 4 };
    assert_eq!(busy_linux.quiet(), Ok(()));
    assert!(busy_linux.bitmaps());
    assert!(!mac(0.0, 3600).bitmaps());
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
    assert_eq!(host.interactive, cfg!(target_os = "macos"));
}

/// Leo's Mac, 2026-12-12: a geometric repack's `pack-objects` at 1.2 GB after 30 minutes. Every
/// repack runs under the memory bounds that halved its peak without slowing it; a Mac's for 10
/// minutes, a server's for 30.
#[test]
fn every_repack_is_bounded_in_memory_and_time() {
    let mac = mac(1.0, 3600).repack_bounds();
    assert_eq!(
        mac.config().join(" "),
        "-c pack.threads=4 -c pack.windowMemory=64m -c core.packedGitLimit=128m \
         -c core.packedGitWindowSize=16m -c pack.deltaCacheSize=32m"
    );
    assert_eq!(mac.limit.as_secs(), 600);
    let server = Host { cpus: 32, ..Host::SERVER }.repack_bounds();
    assert_eq!((server.threads, server.limit.as_secs()), (4, 1800));
    assert_eq!(Host::SERVER.repack_bounds().threads, 1);
}

#[test]
fn a_running_repack_stops_when_the_person_is_back_and_only_then() {
    assert!(person_back(Some(Duration::from_secs(3))).unwrap().contains("last input 3 s ago"));
    assert_eq!(person_back(Some(USER_IDLE)), None);
    assert_eq!(person_back(None), None, "an unreadable input time stops nothing");
    assert!(mac(1.0, 3600).watches_person());
    assert!(!Host::SERVER.watches_person());
    assert!(!Host { user_idle: None, ..mac(1.0, 3600) }.watches_person());
}
