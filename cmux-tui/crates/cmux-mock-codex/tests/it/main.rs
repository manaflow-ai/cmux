//! Consolidated integration test binary for `cmux-mock-codex`.
//!
//! Compiling one binary instead of one per `tests/*.rs` file avoids
//! repeated rustc invocations and link steps for each test file.

#[path = "../support/mod.rs"]
mod support;

#[path = "../acpmux_records.rs"]
mod acpmux_records;
#[path = "../approval_withdrawn.rs"]
mod approval_withdrawn;
#[path = "../exec.rs"]
mod exec;
#[path = "../no_credentials.rs"]
mod no_credentials;
#[path = "../serve_ends.rs"]
mod serve_ends;
#[path = "../shared_server.rs"]
mod shared_server;
#[path = "../through_bridge.rs"]
mod through_bridge;

#[test]
fn every_test_file_in_tests_is_registered() {
    let registered: std::collections::BTreeSet<&str> = [
        "acpmux_records.rs",
        "approval_withdrawn.rs",
        "exec.rs",
        "no_credentials.rs",
        "serve_ends.rs",
        "shared_server.rs",
        "through_bridge.rs",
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
