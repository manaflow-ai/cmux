use super::*;

#[test]
fn the_head_is_the_root_and_subpath_folders_own_files_and_their_harness_folders() {
    for (path, subpath, want) in [
        ("README.md", "", true),
        (".mcp.json", "", true),
        (".claude/skills/a/SKILL.md", "", true),
        ("src/main.rs", "", false),
        (".git/HEAD", "", false),
        ("app/CLAUDE.md", "app/web", true),
        ("app/web/CLAUDE.md", "app/web", true),
        ("app/web/.codex/config.toml", "app/web", true),
        (".agents/skills/review/SKILL.md", "", true),
        ("app/web/.agents/skills/a/SKILL.md", "app/web", true),
        ("app/.claude/settings.json", "app/web", true),
        ("app/web/src/index.ts", "app/web", false),
        ("app/other/CLAUDE.md", "app/web", false),
        ("application/x", "app", false),
        ("README.md", "/app/", true),
    ] {
        assert_eq!(in_head(path, subpath), want, "{path} at {subpath:?}");
    }
}

#[test]
fn start_settings_in_the_root_or_a_subpath_folder_keep_the_head_unmarked() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    std::fs::create_dir_all(root.join("app/web")).unwrap();
    let folders = [Path::new("app"), Path::new("app/web")];
    assert!(head_allowed(root, &folders));
    std::fs::create_dir_all(root.join("app/web/.claude")).unwrap();
    std::fs::write(root.join("app/web/.claude/settings.json"), "{}").unwrap();
    assert!(!head_allowed(root, &folders), "a subpath folder's hooks");
    assert!(head_allowed(root, &[]), "the root alone has none");
    std::fs::create_dir_all(root.join(".claude")).unwrap();
    std::fs::write(root.join(".claude/settings.local.json"), "{}").unwrap();
    assert!(!head_allowed(root, &[]), "the root's hooks");
}

/// Codex's project config and hooks run outside its tool gate, so either keeps the head
/// unmarked, at the root or in a subpath folder.
#[test]
fn codex_project_config_or_hooks_keep_the_head_unmarked() {
    for settings in [".codex/config.toml", ".codex/hooks.json"] {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        std::fs::create_dir_all(root.join("app/.codex")).unwrap();
        std::fs::create_dir_all(root.join(".codex")).unwrap();
        std::fs::write(root.join(".codex/AGENTS.md"), "notes").unwrap();
        assert!(head_allowed(root, &[Path::new("app")]), "{settings}: other files");
        std::fs::write(root.join("app").join(settings), "").unwrap();
        assert!(!head_allowed(root, &[Path::new("app")]), "{settings} in a subpath folder");
        assert!(head_allowed(root, &[]), "{settings}: the root alone has none");
        std::fs::write(root.join(settings), "").unwrap();
        assert!(!head_allowed(root, &[]), "{settings} at the root");
    }
}

/// A project's MCP servers no longer keep the head unmarked: acpmux starts each under
/// `cmux repo mcp-lazy`, which waits for the whole checkout.
#[test]
fn project_mcp_servers_leave_the_head_marked() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    std::fs::create_dir_all(root.join("app")).unwrap();
    let servers = r#"{"mcpServers":{"local":{"command":"node","args":["server.js"]}}}"#;
    std::fs::write(root.join(".mcp.json"), servers).unwrap();
    std::fs::write(root.join("app/.mcp.json"), servers).unwrap();
    assert!(head_allowed(root, &[Path::new("app")]));
}

#[test]
fn a_subpath_folder_link_out_of_the_head_keeps_it_unmarked() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    std::fs::create_dir_all(root.join("app/.claude")).unwrap();
    std::os::unix::fs::symlink("../../docs/a.md", root.join("app/.claude/a.md")).unwrap();
    assert!(head_allowed(root, &[]), "a folder off the head is not read");
    assert!(!head_allowed(root, &[Path::new("app")]));
}

/// Review F1 (cmux#39018): a harness folder linked to a folder resolves, but the head
/// holds only that folder's own files, not the skills below it.
#[test]
fn a_harness_folder_linked_to_a_folder_keeps_the_head_unmarked() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    std::fs::create_dir_all(root.join("skills/review")).unwrap();
    std::fs::write(root.join("skills/review/SKILL.md"), "x").unwrap();
    assert!(head_allowed(root, &[]));
    std::os::unix::fs::symlink(".", root.join(".claude")).unwrap();
    assert!(!head_allowed(root, &[]), "a root harness folder");
    std::fs::remove_file(root.join(".claude")).unwrap();
    std::fs::create_dir_all(root.join(".codex")).unwrap();
    std::os::unix::fs::symlink("../skills", root.join(".codex/skills")).unwrap();
    assert!(!head_allowed(root, &[]), "a folder link inside a harness folder");
    std::fs::remove_file(root.join(".codex/skills")).unwrap();
    std::fs::create_dir_all(root.join("app")).unwrap();
    std::os::unix::fs::symlink("..", root.join("app/.claude")).unwrap();
    assert!(head_allowed(root, &[]), "a folder off the head is not read");
    assert!(!head_allowed(root, &[Path::new("app")]), "a subpath folder's harness folder");
    std::fs::remove_file(root.join("app/.claude")).unwrap();
    std::os::unix::fs::symlink("app", root.join(".claude")).unwrap();
    assert!(
        !head_allowed(root, &[Path::new("app")]),
        "a root harness folder linked to the subpath"
    );
}

#[test]
fn habit_files_are_instructions_manifests_and_lockfiles_at_any_depth() {
    for (path, want) in [
        ("CLAUDE.md", true),
        ("crates/cmux-git/Cargo.toml", true),
        ("packages/web/package.json", true),
        ("packages/web/pnpm-lock.yaml", true),
        ("svc/api/go.mod", true),
        ("app/AGENTS.md", true),
        ("src/main.rs", false),
        ("docs/Cargo.toml.md", false),
        ("vendor/.git/Cargo.toml", false),
        ("notCargo.toml", false),
    ] {
        assert_eq!(habit_file(path), want, "{path}");
    }
}
