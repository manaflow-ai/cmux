use std::fs;
use std::path::PathBuf;

use super::*;

/// A fresh folder under the system temp folder, removed when dropped.
struct Scratch(PathBuf);

impl Scratch {
    fn new(tag: &str) -> Self {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|elapsed| elapsed.as_nanos())
            .unwrap_or_default();
        let dir = std::env::temp_dir()
            .join(format!("cloud-machine-folder-name-{tag}-{}-{nanos}", std::process::id()));
        fs::create_dir_all(&dir).unwrap();
        Self(dir)
    }

    fn path(&self, relative: &str) -> PathBuf {
        let path = self.0.join(relative);
        fs::create_dir_all(&path).unwrap();
        path
    }
}

impl Drop for Scratch {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

fn name(path: &std::path::Path) -> Option<String> {
    base(path.to_str().unwrap(), Some("/Users/someone"))
}

#[test]
fn a_repo_names_its_machine_from_any_folder_inside_it() {
    let scratch = Scratch::new("repo");
    scratch.path("cmux/.git");
    assert_eq!(name(&scratch.path("cmux")).as_deref(), Some("cmux"));
    assert_eq!(name(&scratch.path("cmux/cmux-tui/crates")).as_deref(), Some("cmux"));
}

#[test]
fn a_linked_worktree_is_named_by_its_main_repo() {
    let scratch = Scratch::new("worktree");
    // A bare mirror's worktree (`wt new`): the mirror is `cmux.git`.
    let gitdir = scratch.path("mirrors/manaflow-ai/cmux.git/worktrees/lane--x");
    fs::write(gitdir.join("commondir"), "../..\n").unwrap();
    let checkout = scratch.path("checkouts/cmux/lane--x");
    fs::write(checkout.join(".git"), format!("gitdir: {}\n", gitdir.display())).unwrap();
    assert_eq!(name(&checkout).as_deref(), Some("cmux"));
    // A normal repo's worktree: its common dir is `leo-workspace/.git`.
    let gitdir = scratch.path("leo-workspace/.git/worktrees/side");
    fs::write(gitdir.join("commondir"), "../..").unwrap();
    let side = scratch.path("leo-workspace-side");
    fs::write(side.join(".git"), "gitdir: ../leo-workspace/.git/worktrees/side\n").unwrap();
    assert_eq!(name(&side.join("sub")).as_deref(), Some("leo-workspace"));
}

#[test]
fn a_submodule_or_unreadable_link_is_named_by_its_top() {
    let scratch = Scratch::new("submodule");
    let module = scratch.path("app/vendor/ghostty");
    fs::write(module.join(".git"), "gitdir: ../../.git/modules/ghostty\n").unwrap();
    assert_eq!(name(&module).as_deref(), Some("ghostty"));
}

#[test]
fn a_folder_outside_any_repo_is_named_by_itself() {
    // A path with no `.git` above it (a temp folder may sit inside a checkout on CI).
    let plain = std::path::Path::new("/nonexistent-cloud-machine-name/notes/trip plan");
    assert_eq!(name(plain).as_deref(), Some("trip plan"));
    assert_eq!(
        base("/nonexistent-cloud-machine-name/notes/./trip/..", None).as_deref(),
        Some("notes")
    );
}

#[test]
fn no_name_for_home_the_root_or_a_relative_path() {
    assert_eq!(base("/Users/someone", Some("/Users/someone")), None);
    assert_eq!(base("/Users/someone/", Some("/Users/someone")), None);
    assert_eq!(base("/", None), None);
    assert_eq!(base("", None), None);
    assert_eq!(base("project", None), None);
    assert_eq!(base("/..", None), None);
}
