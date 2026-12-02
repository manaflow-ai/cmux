use std::collections::HashSet;
use std::path::PathBuf;

use super::*;

const BEGIN: &str = "<!-- link-names:capabilities:begin (printed from cmux-mobile-link src/names.rs; CMUX_UPDATE_LINK_NAMES=1 cargo test -p cmux-mobile-link names rewrites it) -->\n";
const END: &str = "<!-- link-names:capabilities:end -->";

fn protocol_path() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../../PROTOCOL.md")
}

/// PROTOCOL.md's table is the one [`ALL`] prints. `CMUX_UPDATE_LINK_NAMES=1` rewrites it.
#[test]
fn protocol_table_is_current() {
    let path = protocol_path();
    let doc = std::fs::read_to_string(&path).unwrap_or_else(|e| panic!("{}: {e}", path.display()));
    let start =
        doc.find(BEGIN).unwrap_or_else(|| panic!("{} has no begin marker", path.display())) + BEGIN.len();
    let end =
        start + doc[start..].find(END).unwrap_or_else(|| panic!("{} has no end marker", path.display()));
    let now = capabilities_table();
    if std::env::var("CMUX_UPDATE_LINK_NAMES").as_deref() == Ok("1") {
        std::fs::write(&path, format!("{}{now}{}", &doc[..start], &doc[end..])).expect("write PROTOCOL.md");
        return;
    }
    assert!(
        doc[start..end] == now,
        "{} capability table is stale: rerun `CMUX_UPDATE_LINK_NAMES=1 cargo test -p cmux-mobile-link names` and commit it",
        path.display()
    );
}

/// The lean stream declares full-screen frames with the shell lines it needs, and every
/// name it declares is in [`ALL`].
#[test]
fn the_lean_stream_declares_full_screen_frames_with_the_shell_lines() {
    for name in TERMINAL_LEAN_STREAM {
        assert!(ALL.iter().any(|capability| capability.name == *name), "{name} is not in ALL");
    }
    for name in [AGENT_CLI_HYBRID, AGENT_CLI_HYBRID_LEAN, TERMINAL_SHELL_LINES, TERMINAL_FULL_SCREEN_FRAMES] {
        assert!(TERMINAL_LEAN_STREAM.contains(&name), "{name}");
    }
}

#[test]
fn every_name_is_unique_and_versioned() {
    let mut seen = HashSet::new();
    for capability in ALL {
        assert!(seen.insert(capability.name), "{} is listed twice", capability.name);
        let (stem, version) = capability.name.rsplit_once("-v").expect("a -vN suffix");
        assert!(
            !stem.is_empty()
                && stem.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
        );
        assert!(version.parse::<u32>().is_ok(), "{}", capability.name);
        assert!(!capability.meaning.contains('|') && !capability.meaning.contains('\n'));
    }
}

#[test]
fn host_service_registry_round_trips() {
    let mut seen = HashSet::new();
    for service in HostService::ALL {
        assert!(seen.insert(service.as_str()), "{} is listed twice", service.as_str());
        assert_eq!(HostService::parse(service.as_str()), Some(*service));
    }
    assert!(HostService::parse("_link.park").is_none());
    assert!(HostService::parse("unknown").is_none());
}
