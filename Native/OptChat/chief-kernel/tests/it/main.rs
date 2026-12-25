//! Consolidated integration test binary for `chief-kernel`.
//!
//! Compiling one binary instead of one per `tests/*.rs` file avoids
//! repeated rustc invocations and link steps for each test file.

#[path = "../ledger.rs"]
mod ledger;
#[path = "../no_team_quirks.rs"]
mod no_team_quirks;
#[path = "../render_system.rs"]
mod render_system;
#[path = "../reply_length.rs"]
mod reply_length;
#[path = "../schedule.rs"]
mod schedule;
#[path = "../subagent_background_tasks.rs"]
mod subagent_background_tasks;
#[path = "../tools.rs"]
mod tools;

#[test]
fn every_test_file_in_tests_is_registered() {
    let registered: std::collections::BTreeSet<&str> = [
        "ledger.rs",
        "no_team_quirks.rs",
        "render_system.rs",
        "reply_length.rs",
        "schedule.rs",
        "subagent_background_tasks.rs",
        "tools.rs",
    ]
    .into_iter()
    .collect();
    let tests_dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("tests");
    let mut on_disk = std::collections::BTreeSet::new();
    for entry in std::fs::read_dir(&tests_dir).expect("read tests dir") {
        let path = entry.expect("dir entry").path();
        if path.extension().and_then(|e| e.to_str()) == Some("rs") {
            on_disk.insert(
                path.file_name()
                    .expect("file name")
                    .to_str()
                    .expect("utf-8 file name")
                    .to_owned(),
            );
        }
    }
    let on_disk_refs: std::collections::BTreeSet<&str> =
        on_disk.iter().map(String::as_str).collect();
    assert_eq!(
        on_disk_refs, registered,
        "chief-kernel: every tests/*.rs file must be wired in tests/it/main.rs or Cargo.toml [[test]]"
    );
}
