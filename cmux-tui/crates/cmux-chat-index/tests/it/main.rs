//! Consolidated integration test binary for `cmux-chat-index`.
//!
//! Compiling one binary instead of one per `tests/*.rs` file avoids
//! repeated rustc invocations and link steps for each test file.

#[path = "../codex_store_reads.rs"]
mod codex_store_reads;
#[path = "../degenerate_transcripts.rs"]
mod degenerate_transcripts;
#[path = "../incremental_merge.rs"]
mod incremental_merge;
#[path = "../incremental_oracle.rs"]
mod incremental_oracle;
#[path = "../perf_bench.rs"]
mod perf_bench;
#[path = "../perf_oracle.rs"]
mod perf_oracle;
#[path = "../session_folders.rs"]
mod session_folders;

#[test]
fn every_test_file_in_tests_is_registered() {
    let registered: std::collections::BTreeSet<&str> = [
        "codex_store_reads.rs",
        "degenerate_transcripts.rs",
        "incremental_merge.rs",
        "incremental_oracle.rs",
        "perf_bench.rs",
        "perf_oracle.rs",
        "scale_stress.rs",
        "session_folders.rs",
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
