//! Consolidated integration test binary for `cmux-history`.
//!
//! Compiling one binary instead of one per `tests/*.rs` file avoids
//! repeated rustc invocations and link steps for each test file.
//! Standalone `[[test]]` entries remain in `Cargo.toml` for files that
//! mutate process-global state, declare helper submodules, or are invoked
//! directly by `--test <name>`.

#[cfg(feature = "sqlite")]
#[path = "../actors.rs"]
mod actors;
#[path = "../agent_activity.rs"]
mod agent_activity;
#[cfg(feature = "sqlite")]
#[path = "../clear_until.rs"]
mod clear_until;
#[cfg(feature = "sqlite")]
#[path = "../corrupt_store.rs"]
mod corrupt_store;
#[path = "../fixtures.rs"]
mod fixtures;
#[cfg(feature = "sqlite")]
#[path = "../import_limits.rs"]
mod import_limits;
#[cfg(feature = "sqlite")]
#[path = "../search_operators.rs"]
mod search_operators;
#[cfg(feature = "sqlite")]
#[path = "../stable_ids.rs"]
mod stable_ids;

#[test]
fn every_test_file_in_tests_is_registered() {
    let registered: std::collections::BTreeSet<&str> = [
        "actors.rs",
        "agent_activity.rs",
        "chat_search_fts_scale.rs",
        "clear_until.rs",
        "corrupt_store.rs",
        "fixtures.rs",
        "import_limits.rs",
        "search_index_scale.rs",
        "search_operators.rs",
        "stable_ids.rs",
        "visits_search_scale.rs",
    ]
    .into_iter()
    .collect();
    let tests_dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("tests");
    let mut on_disk = std::collections::BTreeSet::new();
    for entry in std::fs::read_dir(&tests_dir).expect("read tests dir") {
        let path = entry.expect("dir entry").path();
        if path.extension().and_then(|e| e.to_str()) == Some("rs") {
            on_disk.insert(path.file_name().unwrap().to_string_lossy().into_owned());
        }
    }
    let missing: Vec<_> =
        on_disk.iter().filter(|name| !registered.contains(name.as_str())).cloned().collect();
    assert!(
        missing.is_empty(),
        "unregistered tests/*.rs files (autotests = false): {missing:?}. Add them to tests/it/main.rs or as [[test]] in Cargo.toml."
    );
}
