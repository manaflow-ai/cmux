//! The person reads and edits the Chief's memory files from the command line
//! (https://github.com/manaflow-ai/cmux/issues/66314): `chief memory files list | show |
//! edit | write | forget`. An edit is the person's own (trust person), keeps the file's
//! description and its old text in the history, and the nightly review never writes a
//! forgotten note again.

use optchat_chief::cli::Flags;
use optchat_chief::memory_cli;
use optchat_chief::memory_files::{MemoryFiles, Trust};

fn run(home: &std::path::Path, args: &[&str]) -> Result<String, String> {
    let args: Vec<String> = ["memory", "files"]
        .iter()
        .chain(args)
        .map(|a| (*a).to_owned())
        .collect();
    memory_cli::run(&Flags::parse(&args), home, false)
}

fn seeded() -> (tempfile::TempDir, std::path::PathBuf) {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path().join("default");
    let store = MemoryFiles::open_in(&home.join("optchat")).unwrap();
    store
        .write(
            "notes/standing-rules.md",
            "rules the person gave",
            "# Standing rules\n\n- Reply short.",
            Trust::Dream,
            "dream-1",
        )
        .unwrap();
    (dir, home)
}

#[test]
fn list_and_show_read_the_files() {
    let _env = crate::env_guard::lock();
    let (_dir, home) = seeded();
    let list = run(&home, &[]).unwrap();
    assert!(list.contains("notes/standing-rules.md"), "{list}");
    assert_eq!(run(&home, &["list"]).unwrap(), list);
    assert_eq!(
        run(&home, &["show", "notes/standing-rules.md"]).unwrap(),
        "# Standing rules\n\n- Reply short."
    );
    assert!(
        run(&home, &["show", "index.md"])
            .unwrap()
            .contains("standing-rules")
    );
    assert!(run(&home, &["show", "notes/missing.md"]).is_err());
}

#[test]
fn a_saved_edit_is_the_persons_and_keeps_the_description() {
    let _env = crate::env_guard::lock();
    let (_dir, home) = seeded();
    let store = MemoryFiles::open_in(&home.join("optchat")).unwrap();
    let said = memory_cli::save(
        &store,
        "notes/standing-rules.md",
        "# Standing rules\n\n- Reply short.\n- Link every PR.",
        None,
    )
    .unwrap();
    assert!(said.contains("updated"), "{said}");
    let row = store.get("notes/standing-rules.md").unwrap().unwrap();
    assert_eq!(row.trust, "person");
    assert_eq!(row.run, memory_cli::CLI_RUN);
    assert_eq!(row.description, "rules the person gave");
    assert_eq!(row.version, 2);
    assert!(row.body.ends_with("- Link every PR."));

    // A new file takes its first line as its description.
    memory_cli::save(&store, "notes/editor.md", "# My editor\nzed", None).unwrap();
    let row = store.get("notes/editor.md").unwrap().unwrap();
    assert_eq!(row.description, "My editor");
}

#[test]
fn edit_opens_the_editor_and_saves_what_it_wrote() {
    let mut _env = crate::env_guard::lock();
    let (dir, home) = seeded();
    let script = dir.path().join("fake-editor.sh");
    std::fs::write(
        &script,
        "#!/bin/sh\nprintf -- '- Only this rule.\\n' > \"$1\"\n",
    )
    .unwrap();
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o755)).unwrap();
    }
    // One test sets the editor, so no other test in this binary reads it meanwhile.
    _env.remove("VISUAL");
    _env.set("EDITOR", &script);
    let said = run(&home, &["edit", "notes/standing-rules.md"]).unwrap();
    assert!(said.contains("updated"), "{said}");
    assert_eq!(
        run(&home, &["show", "notes/standing-rules.md"]).unwrap(),
        "- Only this rule."
    );
    // The same text again changes nothing.
    let said = run(&home, &["edit", "notes/standing-rules.md"]).unwrap();
    assert!(said.contains("noop"), "{said}");
    // Not a memory file path: refused before any editor runs.
    assert!(run(&home, &["edit", "../person.md"]).is_err());
}

#[test]
fn forget_removes_a_note_for_good() {
    let _env = crate::env_guard::lock();
    let (_dir, home) = seeded();
    let said = run(&home, &["forget", "notes/standing-rules.md"]).unwrap();
    assert!(said.contains("removed"), "{said}");
    assert!(run(&home, &["show", "notes/standing-rules.md"]).is_err());
    let store = MemoryFiles::open_in(&home.join("optchat")).unwrap();
    assert!(
        store
            .forgotten()
            .unwrap()
            .contains(&"notes/standing-rules.md".to_owned())
    );
}
