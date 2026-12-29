//! Consolidated integration test harness for `cmux-daemon-client`.

use std::fs;
use std::path::Path;

#[cfg(unix)]
#[path = "../app_connection_live.rs"]
mod app_connection_live;
#[cfg(unix)]
#[path = "../app_probe.rs"]
mod app_probe;
#[cfg(unix)]
#[path = "../daemon_attach.rs"]
mod daemon_attach;
#[cfg(unix)]
#[path = "../daemon_attach_live.rs"]
mod daemon_attach_live;
#[path = "../daemon_integration.rs"]
mod daemon_integration;
#[cfg(unix)]
#[path = "../keybindings_changed_live.rs"]
mod keybindings_changed_live;
#[cfg(unix)]
#[path = "../raw_events_live.rs"]
mod raw_events_live;

#[test]
fn every_test_file_in_tests_is_registered() {
    let manifest_dir = Path::new(env!("CARGO_MANIFEST_DIR"));
    let tests_dir = manifest_dir.join("tests");
    let main_src = format!(
        "{}\n{}",
        fs::read_to_string(tests_dir.join("it/main.rs")).unwrap_or_default(),
        fs::read_to_string(tests_dir.join("it_live/main.rs")).unwrap_or_default()
    );
    let cargo_toml = fs::read_to_string(manifest_dir.join("Cargo.toml")).unwrap_or_default();
    let mut missing = Vec::new();
    for entry in fs::read_dir(&tests_dir).unwrap() {
        let path = entry.unwrap().path();
        if path.extension().and_then(|e| e.to_str()) != Some("rs") {
            continue;
        }
        let name = path.file_name().unwrap().to_str().unwrap();
        let in_it = main_src.contains(&format!("../{name}"));
        let in_toml = cargo_toml.contains(&format!("tests/{name}"));
        if !in_it && !in_toml {
            missing.push(name.to_owned());
        }
    }
    missing.sort();
    assert!(
        missing.is_empty(),
        "unregistered integration test file(s) in tests/ (autotests = false): {missing:?}"
    );
}
