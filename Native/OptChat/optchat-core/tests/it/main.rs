//! Consolidated integration test binary for `optchat-core`.
//!
//! Compiling one binary instead of one per `tests/*.rs` file avoids
//! repeated rustc invocations and link steps for each test file.

#[path = "../cache_replay.rs"]
mod cache_replay;
#[path = "../cache_replay_long.rs"]
mod cache_replay_long;
#[path = "../compact_fit.rs"]
mod compact_fit;
#[path = "../compact_refusal.rs"]
mod compact_refusal;
#[path = "../recent_memory.rs"]
mod recent_memory;

#[test]
fn every_test_file_in_tests_is_registered() {
    let registered: std::collections::BTreeSet<&str> = [
        "cache_replay.rs",
        "cache_replay_long.rs",
        "compact_fit.rs",
        "compact_refusal.rs",
        "recent_memory.rs",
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
        "optchat-core: every tests/*.rs file must be wired in tests/it/main.rs or Cargo.toml [[test]]"
    );
}
