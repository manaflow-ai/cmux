//! Consolidated integration test binary for `cmux-server-core`.
//!
//! Compiling one binary instead of one per `tests/*.rs` file avoids
//! repeated rustc invocations and link steps for each test file.
//! Standalone `[[test]]` entries remain in `Cargo.toml` for files that
//! mutate process-global state, declare helper submodules, or are invoked
//! directly by `--test <name>`.

#[path = "../layout_ports.rs"]
mod layout_ports;
#[cfg(feature = "signing")]
#[path = "../manifest_catalog.rs"]
mod manifest_catalog;
#[path = "../pairing.rs"]
mod pairing;
#[path = "../pairing_enrollment.rs"]
mod pairing_enrollment;
#[path = "../pairing_native.rs"]
mod pairing_native;
#[path = "../pg_plan.rs"]
mod pg_plan;
#[path = "../session_units.rs"]
mod session_units;

#[test]
fn every_test_file_in_tests_is_registered() {
    let registered: std::collections::BTreeSet<&str> = [
        "layout_ports.rs",
        "manifest_catalog.rs",
        "pairing.rs",
        "pairing_enrollment.rs",
        "pairing_native.rs",
        "pg_plan.rs",
        "session_units.rs",
        "units_golden.rs",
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
