//! Consolidated integration test harness for `cmux-tui-core`.

#[path = "../support/mod.rs"]
mod support;

#[path = "../color_ownership.rs"]
mod color_ownership;
#[path = "../lock_scope_lints.rs"]
mod lock_scope_lints;
#[path = "../render_scroll.rs"]
mod render_scroll;
#[path = "../reorganize_keeps_content.rs"]
mod reorganize_keeps_content;
#[path = "../split_first_prompt.rs"]
mod split_first_prompt;
#[path = "../sqlite_page_cache.rs"]
mod sqlite_page_cache;
#[path = "../terminal_titles.rs"]
mod terminal_titles;
#[path = "../websocket_listener_rule.rs"]
mod websocket_listener_rule;
#[path = "../websocket_transport.rs"]
mod websocket_transport;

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
