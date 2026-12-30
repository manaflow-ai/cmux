//! Consolidated integration test harness for `cmux-rd-host`.

#[cfg(all(target_os = "macos", feature = "browser-capture", feature = "bench"))]
#[path = "../browser_capture.rs"]
mod browser_capture;
#[cfg(all(target_os = "macos", feature = "browser-capture", feature = "bench"))]
#[path = "../browser_capture_app_client.rs"]
mod browser_capture_app_client;
#[cfg(all(feature = "link", any(target_os = "linux", target_os = "macos")))]
#[path = "../carrier_cli.rs"]
mod carrier_cli;
#[path = "../release_features.rs"]
mod release_features;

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
