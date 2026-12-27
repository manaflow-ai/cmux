//! Consolidated integration test harness for `cmux-rd-link`.

#[cfg(all(feature = "net", unix))]
#[path = "../support/fake_turn.rs"]
mod fake_turn;
#[path = "../support/stun.rs"]
mod stun;

#[path = "../connect_fast.rs"]
mod connect_fast;
#[cfg(all(feature = "net", unix))]
#[path = "../dlink_turn.rs"]
mod dlink_turn;
#[path = "../endpoint.rs"]
mod endpoint;
#[path = "../fast_path.rs"]
mod fast_path;
#[path = "../full_drop.rs"]
mod full_drop;
#[path = "../late_peer.rs"]
mod late_peer;
#[path = "../link.rs"]
mod link;
#[cfg(feature = "net")]
#[path = "../net.rs"]
mod net;
#[path = "../path_timing.rs"]
mod path_timing;
#[path = "../resume.rs"]
mod resume;
#[cfg(all(feature = "net", unix))]
#[path = "../turn.rs"]
mod turn;
#[path = "../turn_client.rs"]
mod turn_client;

#[test]
fn every_test_file_in_tests_is_registered() {
    let manifest_dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR"));
    let cargo_toml = std::fs::read_to_string(manifest_dir.join("Cargo.toml")).unwrap();
    let main_rs = std::fs::read_to_string(manifest_dir.join("tests/it/main.rs")).unwrap();
    let mut missing = Vec::new();
    for entry in std::fs::read_dir(manifest_dir.join("tests")).unwrap() {
        let path = entry.unwrap().path();
        if path.extension().and_then(|e| e.to_str()) != Some("rs") {
            continue;
        }
        let file = path.file_name().unwrap().to_str().unwrap();
        let stem = file.strip_suffix(".rs").unwrap();
        let in_it = main_rs.contains(&format!("../{file}"));
        let in_toml = cargo_toml.contains(&format!("tests/{file}"))
            || cargo_toml.contains(&format!("name = \"{stem}\""));
        if !in_it && !in_toml {
            missing.push(file.to_string());
        }
    }
    assert!(
        missing.is_empty(),
        "unregistered test file(s) in tests/ (autotests = false): {missing:?}"
    );
}
