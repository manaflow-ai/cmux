use super::super::{Census, classify};
use crate::agent_host::tree::{Identity, Under};
use std::path::PathBuf;

fn under(pid: u32, ppid: u32, args: &str) -> Under {
    Under { pid, ppid, args: args.into() }
}

fn who(exe: &str, argv: &[&str]) -> Identity {
    Identity {
        exe: PathBuf::from(exe),
        exec: None,
        argv: argv.iter().map(|s| (*s).to_owned()).collect(),
        cwd: None,
    }
}

#[test]
fn tool_pack_relay_child_counts_as_harness() {
    let root = std::env::temp_dir().join(format!(
        "acpmux-tool-pack-relay-{}-{}",
        std::process::id(),
        uuid::Uuid::new_v4()
    ));
    let app_bin = root.join("cmux.app/Contents/Resources/bin");
    let sha = "20be612c9991a8a4c7c80cfb6bc831e38991d10610a8c9986531a3cd9eae7901";
    let pack_dir = root.join("cache/cmux-next/tool-packs").join(sha);
    let other_dir = root.join("elsewhere");
    std::fs::create_dir_all(&app_bin).unwrap();
    std::fs::create_dir_all(&pack_dir).unwrap();
    std::fs::create_dir_all(&other_dir).unwrap();
    let cmux_bin = app_bin.join("cmux");
    let bridge_link = app_bin.join("cmux-cloud-v2-bridge");
    let pack_bridge = pack_dir.join("cmux-cloud-v2-bridge");
    let rogue_bridge = other_dir.join("cmux-cloud-v2-bridge");
    std::fs::write(&cmux_bin, "").unwrap();
    std::os::unix::fs::symlink(&cmux_bin, &bridge_link).unwrap();
    std::fs::write(&pack_bridge, "").unwrap();
    std::fs::write(&rogue_bridge, "").unwrap();

    let bridge_arg = bridge_link.to_string_lossy().into_owned();
    let leader = Identity {
        exe: cmux_bin,
        exec: Some(bridge_link),
        argv: vec![bridge_arg.clone()],
        cwd: None,
    };
    let pack_child = Identity {
        exe: pack_bridge.clone(),
        exec: Some(pack_bridge),
        argv: vec![bridge_arg.clone()],
        cwd: None,
    };
    let rogue_child = Identity {
        exe: rogue_bridge.clone(),
        exec: Some(rogue_bridge),
        argv: vec![bridge_arg],
        cwd: None,
    };
    let extra_work = who("/usr/bin/make", &["/usr/bin/make", "test"]);

    let found = [under(11, 10, "cmux")];
    let clear = classify(&found, 10, &[], None, |pid| match pid {
        10 => Some(leader.clone()),
        11 => Some(pack_child.clone()),
        _ => None,
    });
    assert!(matches!(clear, Census::Clear), "tool-pack relay child should allow hibernation");

    // A non-tool-pack binary spoofing the same argv must still block hibernation.
    let busy_rogue = classify(&found, 10, &[], None, |pid| match pid {
        10 => Some(leader.clone()),
        11 => Some(rogue_child.clone()),
        _ => None,
    });
    assert!(matches!(busy_rogue, Census::Busy { pid: 11, .. }));

    // Unaccounted work spawned under the tool-pack child must still block hibernation.
    let found_with_work = [under(11, 10, "cmux"), under(12, 11, "make")];
    let busy_work = classify(&found_with_work, 10, &[], None, |pid| match pid {
        10 => Some(leader.clone()),
        11 => Some(pack_child.clone()),
        12 => Some(extra_work.clone()),
        _ => None,
    });
    assert!(matches!(busy_work, Census::Busy { pid: 12, .. }));

    let _ = std::fs::remove_dir_all(root);
}
