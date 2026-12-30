use std::path::PathBuf;

use crate::agent_host::tree::{Identity, Under};
use crate::sidecar_census::{Census, classify};

const SHA: &str = "8bf9da3dfc15dc68f6e598e2ae8e31a274c07ba3deac0141be0117298a65a252";
const SHIM_ARGV0: &str =
    "/Applications/cmux NIGHTLY.app/Contents/Resources/bin/cmux-cloud-v2-bridge";

fn under(pid: u32, ppid: u32, args: &str) -> Under {
    Under { pid, ppid, args: args.to_owned() }
}

fn id(exe: &str, argv: &[&str], exec: Option<&str>) -> Identity {
    Identity {
        exe: PathBuf::from(exe),
        argv: argv.iter().map(|s| (*s).to_owned()).collect(),
        cwd: None,
        exec: exec.map(PathBuf::from),
    }
}

#[test]
fn idle_cloud_v2_bridge_tool_pack_child_is_clear_including_after_bundle_retirement() {
    let found = [under(11, 10, SHIM_ARGV0)];
    let cached_exe =
        format!("/Users/u/Library/Caches/cmux-next/tool-packs/{SHA}/cmux-cloud-v2-bridge");

    // Active bundle: proc_pidpath resolves leader to `.../bin/cmux`.
    let leader_live = id(
        "/Applications/cmux NIGHTLY.app/Contents/Resources/bin/cmux",
        &[SHIM_ARGV0],
        Some(SHIM_ARGV0),
    );
    let child = id(&cached_exe, &[SHIM_ARGV0], Some(&cached_exe));
    let census = classify(&found, 10, &[], None, |pid| match pid {
        10 => Some(leader_live.clone()),
        11 => Some(child.clone()),
        _ => None,
    });
    assert!(matches!(census, Census::Clear));

    // Retired bundle after nightly update: leader exe moved to backup/retired/.../bin/cmux.
    let leader_retired = id(
        "/Users/u/.local/state.noindex/nightly-update/backup/retired/cmux NIGHTLY.app.1798480252/Contents/Resources/bin/cmux",
        &[SHIM_ARGV0],
        Some(SHIM_ARGV0),
    );
    let census = classify(&found, 10, &[], None, |pid| match pid {
        10 => Some(leader_retired.clone()),
        11 => Some(child.clone()),
        _ => None,
    });
    assert!(matches!(census, Census::Clear));

    // Deleted retired bundle: proc_pidpath failed and tree::exe fell back to procargs2_exec_path.
    let leader_deleted = id(SHIM_ARGV0, &[SHIM_ARGV0], Some(SHIM_ARGV0));
    let census = classify(&found, 10, &[], None, |pid| match pid {
        10 => Some(leader_deleted.clone()),
        11 => Some(child.clone()),
        _ => None,
    });
    assert!(matches!(census, Census::Clear));
}

#[test]
fn child_running_under_tool_pack_bridge_or_spoofed_exe_still_blocks_hibernation() {
    let cached_exe =
        format!("/Users/u/Library/Caches/cmux-next/tool-packs/{SHA}/cmux-cloud-v2-bridge");
    let leader = id(
        "/Applications/cmux NIGHTLY.app/Contents/Resources/bin/cmux",
        &[SHIM_ARGV0],
        Some(SHIM_ARGV0),
    );
    let child = id(&cached_exe, &[SHIM_ARGV0], Some(&cached_exe));

    // Real work running under the relayed bridge still keeps the harness up.
    let work = id("/usr/bin/python3", &["/usr/bin/python3", "server.py"], None);
    let with_work = [under(11, 10, SHIM_ARGV0), under(12, 11, "/usr/bin/python3 server.py")];
    let census = classify(&with_work, 10, &[], None, |pid| match pid {
        10 => Some(leader.clone()),
        11 => Some(child.clone()),
        12 => Some(work.clone()),
        _ => None,
    });
    assert!(matches!(census, Census::Busy { pid: 12, ref comm } if comm == "python3"));

    // A child with spoofed argv[0] outside tool-packs/<sha256>/<tool> is refused AND reports
    // the full binary name (`cmux-cloud-v2-bridge`), not `cmux` from splitting `cmux NIGHTLY.app`.
    let spoofed =
        id("/tmp/evil/cmux-cloud-v2-bridge", &[SHIM_ARGV0], Some("/tmp/evil/cmux-cloud-v2-bridge"));
    let one = [under(11, 10, SHIM_ARGV0)];
    let census = classify(&one, 10, &[], None, |pid| match pid {
        10 => Some(leader.clone()),
        11 => Some(spoofed.clone()),
        _ => None,
    });
    assert!(matches!(census, Census::Busy { pid: 11, ref comm } if comm == "cmux-cloud-v2-bridge"));

    // Different args on the tool-pack child do not match.
    let different_args = id(&cached_exe, &[SHIM_ARGV0, "--other"], Some(&cached_exe));
    let census = classify(&one, 10, &[], None, |pid| match pid {
        10 => Some(leader.clone()),
        11 => Some(different_args.clone()),
        _ => None,
    });
    assert!(matches!(census, Census::Busy { pid: 11, ref comm } if comm == "cmux-cloud-v2-bridge"));

    // A non-cmux leader (e.g. claude) spawning a cached tool-pack binary does not match.
    let claude = id("/opt/homebrew/bin/claude", &["/opt/homebrew/bin/claude", "-p"], None);
    let census = classify(&one, 10, &[], None, |pid| match pid {
        10 => Some(claude.clone()),
        11 => Some(child.clone()),
        _ => None,
    });
    assert!(matches!(census, Census::Busy { pid: 11, ref comm } if comm == "cmux-cloud-v2-bridge"));
}
