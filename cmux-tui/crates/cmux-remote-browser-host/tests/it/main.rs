//! Consolidated integration test harness for `cmux-remote-browser-host`.

#[allow(dead_code)]
#[path = "../common/bundle.rs"]
mod common_bundle;

#[path = "../admission.rs"]
mod admission;
#[path = "../handshake.rs"]
mod handshake;
#[path = "../host.rs"]
mod host;
#[path = "../launch.rs"]
mod launch;
#[cfg(target_os = "macos")]
#[path = "../page_background_cef.rs"]
mod page_background_cef;
#[path = "../pump.rs"]
mod pump;
#[cfg(target_os = "macos")]
#[path = "../sandbox_cef.rs"]
mod sandbox_cef;
#[cfg(target_os = "macos")]
#[path = "../shared_host_bench.rs"]
mod shared_host_bench;
#[cfg(target_os = "macos")]
#[path = "../shared_host_cef.rs"]
mod shared_host_cef;
#[path = "../shared_host_crash.rs"]
mod shared_host_crash;
#[path = "../shim_ui.rs"]
mod shim_ui;
#[path = "../supervise.rs"]
mod supervise;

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
