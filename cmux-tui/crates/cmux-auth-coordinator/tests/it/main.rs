//! Consolidated integration test harness for `cmux-auth-coordinator`.

use std::fs;
use std::path::Path;

#[path = "../common/mod.rs"]
mod common;

#[path = "../journey.rs"]
mod journey;
#[path = "../machine_walk.rs"]
mod machine_walk;
#[path = "../phase.rs"]
mod phase;
#[path = "../priming.rs"]
mod priming;
#[path = "../restore.rs"]
mod restore;
#[path = "../sign_in.rs"]
mod sign_in;
#[path = "../sign_out.rs"]
mod sign_out;
#[path = "../stale_answers.rs"]
mod stale_answers;
#[path = "../teams.rs"]
mod teams;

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
