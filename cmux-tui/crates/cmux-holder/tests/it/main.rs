//! Consolidated integration test harness for `cmux-holder`.

use std::fs;
use std::path::Path;

#[cfg(unix)]
#[path = "../support/mod.rs"]
mod support;

#[cfg(unix)]
#[path = "../crash_injection.rs"]
mod crash_injection;
#[cfg(unix)]
#[path = "../descriptor_exhaustion.rs"]
mod descriptor_exhaustion;
#[cfg(unix)]
#[path = "../descriptors.rs"]
mod descriptors;
#[cfg(unix)]
#[path = "../holder_loop.rs"]
mod holder_loop;
#[cfg(unix)]
#[path = "../link.rs"]
mod link;
#[cfg(unix)]
#[path = "../link_bench.rs"]
mod link_bench;
#[cfg(unix)]
#[path = "../link_suspend.rs"]
mod link_suspend;
#[cfg(unix)]
#[path = "../spawn_race.rs"]
mod spawn_race;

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
