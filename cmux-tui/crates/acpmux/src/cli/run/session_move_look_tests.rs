use super::*;

fn write(p: &Path, text: &str) {
    std::fs::create_dir_all(p.parent().unwrap()).unwrap();
    std::fs::write(p, text).unwrap();
}

/// A move through the hub makes the chat's worktree here from the origin (`transfer_pull.rs`):
/// the branch can hold such a folder too, and the message names the chat's folder.
#[test]
fn a_hub_moves_folder_is_no_repository_its_branch_holds() {
    let base = tempfile::Builder::new().prefix("amx-hub-look-").tempdir().unwrap();
    let origin = base.path().join("origin");
    for name in ["plain/f", "sub/HEAD", "sub/config", "sub/objects/k", "sub/refs/k"] {
        write(&origin.join(name), if name == "sub/HEAD" { "ref: refs/heads/topic\n" } else { "" });
    }
    for args in [
        &["init", "-q", "-b", "topic"][..],
        &["add", "-A"],
        &["-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-qm", "one"],
    ] {
        let git = StdCommand::new("git").args(args).current_dir(&origin).status();
        assert!(git.unwrap().success(), "{args:?}");
    }
    let repo = base.path().file_name().unwrap().to_string_lossy().into_owned();
    let make = |subdir: &str| {
        prepare_folder_here(&Folder::Worktree {
            repo: format!("amx-test/{repo}"),
            url: format!("file://{}", origin.display()),
            branch: "topic".into(),
            subdir: subdir.into(),
            dirty: false,
            snapshot: false,
        })
    };
    let (sub, plain) = (make("sub"), make("plain"));
    // Its checkouts are made below the home folder.
    let made = dirs::home_dir().unwrap().join(format!("Projects/checkouts/amx-test-{repo}"));
    std::fs::remove_dir_all(made).unwrap();
    let why = format!("{:#}", sub.expect_err("git finds another repository in sub"));
    assert!(why.contains("repository of its own"), "{why}");
    assert!(plain.unwrap().ends_with("/plain"));
}
