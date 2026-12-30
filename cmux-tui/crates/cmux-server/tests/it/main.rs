//! Consolidated integration test binary for `cmux-server`.
//!
//! Compiling one binary instead of one per `tests/*.rs` file avoids
//! repeated rustc invocations and link steps for each test file.
//! Standalone `[[test]]` entries remain in `Cargo.toml` for files that
//! mutate process-global state, declare helper submodules, or are invoked
//! directly by `--test <name>`.

#[path = "../common/mod.rs"]
mod common;

#[path = "../acl.rs"]
mod acl;
#[path = "../binary_identity.rs"]
mod binary_identity;
#[path = "../cli.rs"]
mod cli;
#[path = "../health.rs"]
mod health;
#[path = "../keys.rs"]
mod keys;
#[path = "../pairing.rs"]
mod pairing;
#[path = "../pairing_cli.rs"]
mod pairing_cli;
#[path = "../pairing_invite.rs"]
mod pairing_invite;
#[path = "../pairing_native.rs"]
mod pairing_native;
#[path = "../pairing_unpair.rs"]
mod pairing_unpair;
#[path = "../pg_integration.rs"]
mod pg_integration;
#[path = "../remove_unit.rs"]
mod remove_unit;
#[path = "../seeded_secret.rs"]
mod seeded_secret;
#[path = "../service_ownership.rs"]
mod service_ownership;
#[path = "../session_service.rs"]
mod session_service;

#[test]
fn every_test_file_in_tests_is_registered() {
    let registered: std::collections::BTreeSet<&str> = [
        "acl.rs",
        "binary_identity.rs",
        "cli.rs",
        "health.rs",
        "keys.rs",
        "pairing.rs",
        "pairing_cli.rs",
        "pairing_invite.rs",
        "pairing_native.rs",
        "pairing_unpair.rs",
        "pause_gate.rs",
        "pg_integration.rs",
        "remove_unit.rs",
        "seeded_secret.rs",
        "service_ownership.rs",
        "session_service.rs",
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
