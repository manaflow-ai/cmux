use super::*;
use std::collections::HashSet;
use std::path::{Path, PathBuf};

/// Every kind maps to a glyph, no two kinds share one, and the wire names round-trip.
#[test]
fn every_kind_maps_to_its_own_glyph() {
    let mut symbols = HashSet::new();
    for kind in DeviceKind::ALL {
        assert!(!kind.symbol().is_empty(), "{kind} has no glyph");
        assert!(symbols.insert(kind.symbol()), "{kind} shares the glyph {}", kind.symbol());
        assert_eq!(DeviceKind::parse(kind.as_str()), kind);
        let wire = serde_json::to_value(kind).unwrap();
        assert_eq!(
            wire,
            serde_json::json!(kind.as_str()),
            "serde and as_str disagree for {kind:?}"
        );
    }
    assert_eq!(DeviceKind::parse("toaster"), DeviceKind::Generic);
}

/// The web's copy of the table is this crate's table (`CMUX_DEVICE_KIND_WRITE=1` rewrites it).
#[test]
fn web_glyph_table_is_current() {
    let path = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../../webviews/src/ui/deviceGlyphKinds.json");
    let want = glyph_table_json();
    if std::env::var_os("CMUX_DEVICE_KIND_WRITE").is_some() {
        std::fs::write(&path, &want).unwrap();
    }
    let have = std::fs::read_to_string(&path).unwrap_or_default();
    assert_eq!(have, want, "{} is stale: rerun with CMUX_DEVICE_KIND_WRITE=1", path.display());
}

#[test]
fn mac_models_name_their_line() {
    for (model, kind) in [
        ("MacBookAir10,1", DeviceKind::MacBook),
        ("MacBookPro18,3", DeviceKind::MacBook),
        ("Macmini9,1", DeviceKind::MacMini),
        ("iMac21,1", DeviceKind::IMac),
        ("iMacPro1,1", DeviceKind::IMac),
        ("MacPro7,1", DeviceKind::MacPro),
        ("Mac13,2", DeviceKind::MacStudio),
        ("Mac14,2", DeviceKind::MacBook),
        ("Mac14,3", DeviceKind::MacMini),
        ("Mac14,8", DeviceKind::MacPro),
        ("Mac15,5", DeviceKind::IMac),
        ("Mac16,10", DeviceKind::MacMini),
        ("Mac16,13", DeviceKind::MacBook),
        (" Mac16,9\n", DeviceKind::MacStudio),
        ("Mac99,1", DeviceKind::Generic),
        ("", DeviceKind::Generic),
    ] {
        assert_eq!(DeviceKind::from_mac_model(model), kind, "{model:?}");
    }
}

#[test]
fn an_os_alone_names_only_phones_and_tablets() {
    assert_eq!(DeviceKind::from_os("iOS"), DeviceKind::IPhone);
    assert_eq!(DeviceKind::from_os("iPadOS"), DeviceKind::IPad);
    assert_eq!(DeviceKind::from_os("macOS"), DeviceKind::Generic);
    assert_eq!(DeviceKind::from_os("linux"), DeviceKind::Generic);
}

fn fixture(files: &[(&str, &str)]) -> tempdir::Dir {
    let dir = tempdir::Dir::new();
    for (path, text) in files {
        let path = dir.0.join(path);
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(path, text).unwrap();
    }
    dir
}

#[test]
fn linux_reads_desktop_chassis_and_virtualization() {
    let cases: [(&[(&str, &str)], DeviceKind); 6] = [
        // A cloud VM: QEMU DMI, the hypervisor flag, no desktop.
        (
            &[
                ("sys/class/dmi/id/sys_vendor", "QEMU\n"),
                ("sys/class/dmi/id/chassis_type", "1\n"),
                ("proc/cpuinfo", "flags\t: fpu vme hypervisor\n"),
            ],
            DeviceKind::LinuxServer,
        ),
        // A workstation with GNOME installed.
        (
            &[("usr/share/xsessions/gnome.desktop", ""), ("sys/class/dmi/id/chassis_type", "3\n")],
            DeviceKind::LinuxDesktop,
        ),
        // A laptop with a running Wayland session and no session files.
        (&[("run/user/1000/wayland-0", "")], DeviceKind::LinuxDesktop),
        // A bare-metal laptop chassis without a desktop.
        (&[("sys/class/dmi/id/chassis_type", "10\n")], DeviceKind::LinuxDesktop),
        // A rack server.
        (&[("sys/class/dmi/id/chassis_type", "23\n")], DeviceKind::LinuxServer),
        // A container: no DMI at all.
        (&[(".dockerenv", "")], DeviceKind::LinuxServer),
    ];
    for (files, kind) in cases {
        let dir = fixture(files);
        assert_eq!(linux_facts(&dir.0).kind(), kind, "{files:?}");
    }
    assert_eq!(linux_facts(Path::new("/nonexistent-root")).kind(), DeviceKind::LinuxServer);
}

/// Leo, 2026-11-16: "i wanna see all of ur screens from my nightly app lol". A headless VM with
/// `cmux-rd linux-host enable` run has no X socket until a share starts its virtual display, so
/// its screen host's user unit is what makes it a desktop the hub shares; the same VM without
/// one stays a server with nothing to press.
#[test]
fn a_screen_host_makes_a_headless_vm_a_desktop() {
    use crate::screen::{NoScreen, Screen, ScreenRoute, offer};
    let vm: &[(&str, &str)] = &[
        ("sys/class/dmi/id/sys_vendor", "Google\n"),
        ("sys/class/dmi/id/product_name", "Google Compute Engine\n"),
        ("proc/cpuinfo", "flags\t: fpu vme hypervisor\n"),
    ];
    let root = fixture(vm);
    let config = fixture(&[("systemd/user/cmux-screen-host.service", "[Unit]\n")]);
    let bare = fixture(&[("systemd/user/other.service", "")]);

    let with_host = linux_facts_for(&root.0, Some(&config.0));
    assert!(with_host.screen_host);
    assert_eq!(with_host.kind(), DeviceKind::LinuxDesktop);
    assert_eq!(
        offer(with_host.kind(), Some("linux"), true),
        Screen::View { route: ScreenRoute::Hub }
    );
    assert_eq!(
        offer(with_host.kind(), Some("linux"), false),
        Screen::None { reason: NoScreen::Offline }
    );

    for facts in [linux_facts_for(&root.0, Some(&bare.0)), linux_facts(&root.0)] {
        assert!(!facts.screen_host);
        assert_eq!(facts.kind(), DeviceKind::LinuxServer);
        assert_eq!(
            offer(facts.kind(), Some("linux"), true),
            Screen::None { reason: NoScreen::NoDesktop }
        );
    }
}

/// A host enabled after the process first asked is seen on the next ask: the unit is checked
/// each time, not cached for the life of the process.
#[test]
fn a_screen_host_enabled_later_is_seen_without_a_restart() {
    let config = tempdir::Dir::new();
    assert!(!screen_host_installed(&config.0));
    let unit = config.0.join("systemd/user").join(SCREEN_HOST_UNIT);
    std::fs::create_dir_all(unit.parent().unwrap()).unwrap();
    std::fs::write(&unit, "[Unit]\n").unwrap();
    assert!(screen_host_installed(&config.0));
    std::fs::remove_file(&unit).unwrap();
    assert!(!screen_host_installed(&config.0));
}

/// The unit name is the one `cmux-rd linux-host enable` writes (`cmux-rd-host`'s unit file).
#[test]
fn the_screen_host_unit_is_the_one_cmux_rd_writes() {
    let unit = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../cmux-rd-host/systemd")
        .join(SCREEN_HOST_UNIT);
    assert!(unit.is_file(), "{} is missing", unit.display());
}

/// A scratch directory removed when dropped (no tempfile dependency).
/// A person's pick names the glyph (Leo, 2026-10-20: "if you want to add your own icon for your
/// machine, sure"); no file, an empty one or a typo keeps the detected kind.
#[test]
fn a_chosen_kind_names_the_glyph_and_a_typo_keeps_the_detected_one() {
    let home = tempdir::Dir::new();
    assert_eq!(chosen_kind_in(&home.0), None);
    let file = home.0.join(CHOSEN_KIND_FILE);
    std::fs::create_dir_all(file.parent().unwrap()).unwrap();
    for kind in DeviceKind::ALL {
        std::fs::write(&file, format!("{kind}\n")).unwrap();
        assert_eq!(chosen_kind_in(&home.0), Some(kind));
    }
    for junk in ["", "  \n", "toaster", "Mac-Mini"] {
        std::fs::write(&file, junk).unwrap();
        assert_eq!(chosen_kind_in(&home.0), None, "{junk:?}");
    }
}

mod tempdir {
    use std::path::PathBuf;
    use std::sync::atomic::{AtomicU32, Ordering};

    pub(super) struct Dir(pub PathBuf);

    impl Dir {
        pub(super) fn new() -> Dir {
            static N: AtomicU32 = AtomicU32::new(0);
            let path = std::env::temp_dir().join(format!(
                "cmux-device-kind-{}-{}",
                std::process::id(),
                N.fetch_add(1, Ordering::SeqCst)
            ));
            std::fs::create_dir_all(&path).unwrap();
            Dir(path)
        }
    }

    impl Drop for Dir {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }
}

#[test]
fn every_apple_silicon_table_entry_matches_from_mac_model() {
    for &(id, expected) in APPLE_SILICON_MODELS {
        assert_eq!(DeviceKind::from_mac_model(id), expected, "{id}");
    }
    for unknown in ["Mac13,3", "Mac14,0", "Mac14,1", "Mac16,4", "Mac17,1", "Mac14,01"] {
        assert_eq!(DeviceKind::from_mac_model(unknown), DeviceKind::Generic, "{unknown}");
    }
}

#[test]
fn parse_rejects_near_miss_hash_collisions() {
    for bogus in ["mac-stxxio", "ixxc", "macxxxx", "mac-pxo", "linux-desktqp", "cloxd", ""] {
        assert_eq!(DeviceKind::parse(bogus), DeviceKind::Generic, "{bogus:?}");
    }
}

#[test]
fn linux_facts_handles_large_cpuinfo_and_split_dmi_words() {
    let mut padding = String::new();
    for i in 0..120 {
        padding.push_str(&format!("processor\t: {i}\nmodel name\t: Some Long CPU Name Here\n"));
    }
    padding.push_str("flags\t\t: fpu sse hypervisor avx\n");
    let dir = fixture(&[("proc/cpuinfo", &padding)]);
    assert!(linux_facts(&dir.0).virtual_machine);

    let dmi_dir = fixture(&[
        ("sys/class/dmi/id/sys_vendor", "Virtual"),
        ("sys/class/dmi/id/product_name", "Machine"),
    ]);
    assert!(linux_facts(&dmi_dir.0).virtual_machine);
}

#[test]
fn fast_paths_match_tables_and_handle_long_dmi_and_case_variants() {
    for &(model, expected) in APPLE_SILICON_MODELS {
        assert_eq!(DeviceKind::from_mac_model(model), expected, "{model}");
    }
    for kind in DeviceKind::ALL {
        assert_eq!(DeviceKind::parse(kind.as_str()), kind);
        assert_eq!(DeviceKind::parse_exact(kind.as_str()), Some(kind));
    }
    assert_eq!(DeviceKind::parse("unknown"), DeviceKind::Generic);
    assert_eq!(DeviceKind::parse_exact("unknown"), None);
    assert_eq!(DeviceKind::from_os("iOS"), DeviceKind::IPhone);
    assert_eq!(DeviceKind::from_os("iPadOS"), DeviceKind::IPad);
    assert_eq!(DeviceKind::from_os("macOS"), DeviceKind::Generic);

    // Exhaustively verify SMBIOS personal chassis bitmask against every u8 value.
    const PERSONAL: [u8; 18] = [3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 14, 15, 16, 30, 31, 32, 35, 36];
    for t in 0..=u8::MAX {
        let facts = LinuxFacts { chassis_type: Some(t), ..LinuxFacts::default() };
        let expected =
            if PERSONAL.contains(&t) { DeviceKind::LinuxDesktop } else { DeviceKind::LinuxServer };
        assert_eq!(facts.kind(), expected, "chassis_type={t}");
    }

    // Verify DMI overflow past 512-byte stack buffer still detects VM words.
    let dir = tempdir::Dir::new();
    let dmi_dir = dir.0.join("sys/class/dmi/id");
    std::fs::create_dir_all(&dmi_dir).unwrap();
    let long_vendor = format!("{} ", "A".repeat(600));
    std::fs::write(dmi_dir.join("sys_vendor"), long_vendor).unwrap();
    std::fs::write(dmi_dir.join("product_name"), "Standard PC (QEMU)").unwrap();
    assert!(linux_facts(&dir.0).virtual_machine);
}
