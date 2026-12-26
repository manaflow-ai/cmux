//! Consolidated integration test harness for `cmux-team-messaging`.

use std::fs;
use std::path::Path;

#[path = "../common/mod.rs"]
mod common;

#[path = "../customization.rs"]
mod customization;
#[path = "../doc_room.rs"]
mod doc_room;
#[path = "../flows.rs"]
mod flows;
#[path = "../knowledge.rs"]
mod knowledge;
#[path = "../navigator.rs"]
mod navigator;
#[path = "../picker.rs"]
mod picker;
#[path = "../props.rs"]
mod props;
#[path = "../session_info.rs"]
mod session_info;
#[path = "../settings.rs"]
mod settings;
#[path = "../shared_doc.rs"]
mod shared_doc;

#[test]
fn every_test_file_in_tests_is_registered() {
    let manifest_dir = Path::new(env!("CARGO_MANIFEST_DIR"));
    let tests_dir = manifest_dir.join("tests");
    let main_src = fs::read_to_string(tests_dir.join("it/main.rs")).unwrap_or_default();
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
