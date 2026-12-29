//! Consolidated integration test harness for `cmux-tui-core`.

#[path = "../support/mod.rs"]
mod support;

#[cfg(unix)]
#[path = "../activity.rs"]
mod activity;
#[path = "../attach_mode_bench.rs"]
mod attach_mode_bench;
#[path = "../color_ownership.rs"]
mod color_ownership;
#[cfg(unix)]
#[path = "../daemon_socket_rtt.rs"]
mod daemon_socket_rtt;
#[cfg(unix)]
#[path = "../diff_comments.rs"]
mod diff_comments;
#[cfg(unix)]
#[path = "../frontend_hello.rs"]
mod frontend_hello;
#[cfg(unix)]
#[path = "../git_diff_context.rs"]
mod git_diff_context;
#[cfg(unix)]
#[path = "../git_files_list.rs"]
mod git_files_list;
#[cfg(unix)]
#[path = "../git_opens_own_work_tree.rs"]
mod git_opens_own_work_tree;
#[path = "../kitty_file_media.rs"]
mod kitty_file_media;
#[cfg(unix)]
#[path = "../launch_credential.rs"]
mod launch_credential;
#[path = "../lock_scope_lints.rs"]
mod lock_scope_lints;
#[cfg(unix)]
#[path = "../native_hosted_browser_provider.rs"]
mod native_hosted_browser_provider;
#[cfg(unix)]
#[path = "../phone_link.rs"]
mod phone_link;
#[path = "../pty.rs"]
mod pty;
#[path = "../render_scroll.rs"]
mod render_scroll;
#[path = "../reorganize_keeps_content.rs"]
mod reorganize_keeps_content;
#[path = "../split_first_prompt.rs"]
mod split_first_prompt;
#[path = "../sqlite_page_cache.rs"]
mod sqlite_page_cache;
#[cfg(any(target_os = "linux", target_os = "macos"))]
#[path = "../terminal_ports.rs"]
mod terminal_ports;
#[cfg(unix)]
#[path = "../terminal_resources.rs"]
mod terminal_resources;
#[path = "../terminal_titles.rs"]
mod terminal_titles;
#[cfg(unix)]
#[path = "../url_open.rs"]
mod url_open;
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
