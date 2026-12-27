//! Consolidated integration test binary for `optchat-host`.
//!
//! Compiling one binary instead of one per `tests/*.rs` file avoids
//! repeated rustc invocations and link steps for each test file.

#[path = "../common/mod.rs"]
mod common;

#[path = "../bench.rs"]
mod bench;
#[path = "../compaction_recall.rs"]
mod compaction_recall;
#[path = "../live.rs"]
mod live;
#[path = "../preview_budget.rs"]
mod preview_budget;
#[path = "../refusal_fallback.rs"]
mod refusal_fallback;
#[path = "../replay.rs"]
mod replay;
#[path = "../session_header.rs"]
mod session_header;
#[path = "../start.rs"]
mod start;
#[path = "../stuck_recovery.rs"]
mod stuck_recovery;

#[test]
fn every_test_file_in_tests_is_registered() {
    let registered: std::collections::BTreeSet<&str> = [
        "bench.rs",
        "compaction_recall.rs",
        "live.rs",
        "lock.rs",
        "preview_budget.rs",
        "refusal_fallback.rs",
        "replay.rs",
        "session_header.rs",
        "start.rs",
        "stuck_recovery.rs",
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
        on_disk_refs,
        registered,
        "optchat-host: every tests/*.rs file must be wired in tests/it/main.rs or Cargo.toml [[test]]"
    );
}
