//! Consolidated integration test binary for `cmux-rd-engine`.
//!
//! Compiling one binary instead of one per `tests/*.rs` file avoids
//! repeated rustc invocations and link steps for each test file.
//! Standalone `[[test]]` entries remain in `Cargo.toml` for files that
//! mutate process-global state, declare helper submodules, or are invoked
//! directly by `--test <name>`.

#[path = "../clock.rs"]
mod clock;
#[path = "../engine.rs"]
mod engine;
#[path = "../fps.rs"]
mod fps;
#[path = "../loss_one_rtt.rs"]
mod loss_one_rtt;
#[path = "../loss_reorder.rs"]
mod loss_reorder;
#[path = "../resolution.rs"]
mod resolution;
#[path = "../rfi.rs"]
mod rfi;
#[path = "../streams.rs"]
mod streams;
#[path = "../upstream.rs"]
mod upstream;

#[test]
fn every_test_file_in_tests_is_registered() {
    let registered: std::collections::BTreeSet<&str> = [
        "clock.rs",
        "engine.rs",
        "fps.rs",
        "loss_one_rtt.rs",
        "loss_reorder.rs",
        "resolution.rs",
        "rfi.rs",
        "streams.rs",
        "upstream.rs",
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
