//! Consolidated integration test binary for `cmux-transport`.
//!
//! Compiling one binary instead of one per `tests/*.rs` file avoids
//! repeated rustc invocations and link steps for each test file.

#[path = "../hop_sim.rs"]
mod hop_sim;
#[path = "../hop_vectors.rs"]
mod hop_vectors;
#[cfg(feature = "hub-seal")]
#[path = "../hub_scoreboard.rs"]
mod hub_scoreboard;
#[cfg(feature = "hub-seal")]
#[path = "../hub_vectors.rs"]
mod hub_vectors;
#[path = "../relay_vectors.rs"]
mod relay_vectors;

#[test]
fn every_test_file_in_tests_is_registered() {
    let registered: std::collections::BTreeSet<&str> = [
        "hop_sim.rs",
        "hop_vectors.rs",
        "hub_scoreboard.rs",
        "hub_vectors.rs",
        "relay_vectors.rs",
        "wire_lockstep.rs",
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
