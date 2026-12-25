use super::install;
use crate::config::startup_seams::Count;

fn files() -> Vec<(String, Vec<u8>)> {
    vec![
        (".claude-plugin/plugin.json".into(), b"{}".to_vec()),
        ("skills/a/SKILL.md".into(), b"# A".to_vec()),
        ("skills/a/references/more.md".into(), b"more".to_vec()),
    ]
}

/// The gate failed when a session's start waited on one disk sync per skill file.
#[test]
fn a_session_start_waits_on_no_disk_sync_for_its_skills() {
    let state = tempfile::tempdir().unwrap();
    let syncs = Count::syncs(state.path());
    crate::agent_tools::materialize(state.path(), |_| true).unwrap();
    let person = tempfile::tempdir().unwrap();
    std::fs::write(person.path().join("SKILL.md"), "# Mine").unwrap();
    let mine = crate::agent_guidance::UserSkill {
        name: "mine".into(),
        description: "mine".into(),
        dir: person.path().to_path_buf(),
    };
    crate::agent_guidance::materialize_user_plugin(state.path(), &[mine]).unwrap().unwrap();
    assert_eq!(syncs.get(), 0);
}

/// What a power loss can leave of files that were never synced: empty, cut or missing.
#[test]
fn a_damaged_folder_is_written_again() {
    let state = tempfile::tempdir().unwrap();
    let dir = install(state.path(), "x", &files()).unwrap();
    let skill = dir.join("skills/a/SKILL.md");
    let damages: [fn(&std::path::Path); 3] = [
        |file| std::fs::write(file, "").unwrap(),
        |file| std::fs::write(file, "#").unwrap(),
        |file| std::fs::remove_file(file).unwrap(),
    ];
    for damage in damages {
        damage(&skill);
        assert_eq!(install(state.path(), "x", &files()).unwrap(), dir);
        assert_eq!(std::fs::read(&skill).unwrap(), b"# A");
        assert_eq!(std::fs::read_dir(state.path()).unwrap().count(), 1, "no copy stays behind");
    }
}

/// An intact folder is used as it is: agents of running sessions read it.
#[test]
fn an_intact_folder_is_left_alone() {
    let state = tempfile::tempdir().unwrap();
    let dir = install(state.path(), "x", &files()).unwrap();
    std::fs::write(dir.join("mark"), "").unwrap();
    assert_eq!(install(state.path(), "x", &files()).unwrap(), dir);
    assert!(dir.join("mark").exists());
}

#[test]
fn sessions_starting_together_all_get_the_folder() {
    let state = tempfile::tempdir().unwrap();
    std::thread::scope(|scope| {
        for _ in 0..8 {
            scope.spawn(|| install(state.path(), "x", &files()).unwrap());
        }
    });
    assert!(super::holds(&state.path().join("x"), &files()));
    assert_eq!(std::fs::read_dir(state.path()).unwrap().count(), 1, "no copy stays behind");
}
