//! Consolidated integration tests for `cmux-design-core` as one test binary.
//!
//! Merging standalone `tests/*.rs` files into one binary avoids compiling and linking
//! dozens of separate test crates on every incremental edit and CI clippy pass.

#[path = "../dialog.rs"]
mod dialog;
#[path = "../ffi.rs"]
mod ffi;
#[path = "../hover.rs"]
mod hover;
#[path = "../launch.rs"]
mod launch;
#[path = "../menu.rs"]
mod menu;
#[path = "../motion.rs"]
mod motion;
#[path = "../motion_path.rs"]
mod motion_path;
#[path = "../motion_schedules.rs"]
mod motion_schedules;
#[path = "../overlay.rs"]
mod overlay;
#[path = "../popup_model.rs"]
mod popup_model;
#[path = "../schedules.rs"]
mod schedules;
#[path = "../status.rs"]
mod status;
#[path = "../theme_scope.rs"]
mod theme_scope;
#[path = "../theme_web.rs"]
mod theme_web;
#[path = "../toast.rs"]
mod toast;
#[path = "../tokens.rs"]
mod tokens;
#[path = "../wallpaper.rs"]
mod wallpaper;
#[path = "../wallpaper_catalog.rs"]
mod wallpaper_catalog;
#[path = "../wallpaper_catalog_apple.rs"]
mod wallpaper_catalog_apple;
#[path = "../wallpaper_catalog_images.rs"]
mod wallpaper_catalog_images;
#[path = "../window.rs"]
mod window;
#[path = "../window_policy.rs"]
mod window_policy;

#[test]
fn every_test_file_in_tests_is_registered() {
    let manifest_dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR"));
    let tests_dir = manifest_dir.join("tests");
    let main_src = std::fs::read_to_string(tests_dir.join("it/main.rs")).unwrap_or_default();
    let cargo_toml = std::fs::read_to_string(manifest_dir.join("Cargo.toml")).unwrap_or_default();
    let mut missing = Vec::new();
    if let Ok(entries) = std::fs::read_dir(&tests_dir) {
        for entry in entries.flatten() {
            let path = entry.path();
            if path.extension().and_then(|e| e.to_str()) != Some("rs") {
                continue;
            }
            let Some(name) = path.file_name().and_then(|n| n.to_str()) else {
                continue;
            };
            let in_it = main_src.contains(&format!("../{name}"));
            let in_toml = cargo_toml.contains(&format!("tests/{name}"));
            if !in_it && !in_toml {
                missing.push(name.to_owned());
            }
        }
    }
    missing.sort();
    assert!(
        missing.is_empty(),
        "unregistered integration test file(s) in tests/ (add to tests/it/main.rs or [[test]] in Cargo.toml): {missing:?}"
    );
}
