//! The per-terminal history files and the classic copy. The real shells
//! are in `shell_integration/terminal_history_tests.rs`.

use super::*;

const PANEL: &str = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee";

fn temp_dir(name: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!(
        "cmux-tui-terminal-history-files-{name}-{}-{}",
        std::process::id(),
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos()
    ));
    fs::create_dir_all(&dir).unwrap();
    dir
}

#[cfg(unix)]
fn mode(path: &Path) -> u32 {
    use std::os::unix::fs::PermissionsExt;
    fs::metadata(path).unwrap().permissions().mode() & 0o777
}

fn classic_history(home: &Path, text: &str) {
    let file = cmux_classic_import::history::file(home, PANEL).unwrap();
    fs::create_dir_all(file.parent().unwrap()).unwrap();
    fs::write(file, text).unwrap();
}

#[test]
fn each_terminal_gets_its_own_file_in_a_private_directory() {
    let root = temp_dir("own");
    let dir = directory_in(&root);
    let (a, b) = (TerminalPublicId::random().unwrap(), TerminalPublicId::random().unwrap());
    let mut env = Vec::new();
    let file = prepare(Some(&dir), &a, &mut env, None).unwrap();
    assert_eq!(file, root.join(DIRECTORY).join(format!("{}.history", a.as_str())));
    assert_ne!(prepare(Some(&dir), &b, &mut env, None).unwrap(), file);
    #[cfg(unix)]
    assert_eq!(mode(&root.join(DIRECTORY)), 0o700, "the directory is private");
    // The shell makes the file; the daemon only names it.
    assert!(!file.exists());
    let _ = fs::remove_dir_all(root);
}

#[test]
fn an_incognito_terminal_gets_no_file_and_no_classic_copy() {
    let root = temp_dir("incognito");
    let home = root.join("home");
    classic_history(&home, "echo classic\n");
    let dir = directory_in(&root);
    let terminal = TerminalPublicId::random().unwrap();
    let mut env = vec![(CLASSIC_HISTORY_ENV.to_string(), PANEL.to_string())];
    crate::shell_integration::keep_no_history(&mut env);
    assert_eq!(prepare(Some(&dir), &terminal, &mut env, Some(&home)), None);
    assert!(!dir.path(&terminal).exists());
    assert!(
        env.iter().all(|(key, _)| key != CLASSIC_HISTORY_ENV),
        "the key never reaches the shell"
    );
    let _ = fs::remove_dir_all(root);
}

#[test]
fn a_migrated_terminal_starts_with_its_classic_history_once() {
    let root = temp_dir("classic");
    let home = root.join("home");
    classic_history(&home, "echo one\necho two\n");
    let dir = directory_in(&root);
    let terminal = TerminalPublicId::random().unwrap();
    let mut env = vec![
        ("HOME".to_string(), "/x".to_string()),
        (CLASSIC_HISTORY_ENV.to_string(), PANEL.to_uppercase()),
    ];
    let file = prepare(Some(&dir), &terminal, &mut env, Some(&home)).unwrap();
    assert_eq!(fs::read_to_string(&file).unwrap(), "echo one\necho two\n");
    #[cfg(unix)]
    assert_eq!(mode(&file), 0o600, "the file is private");
    assert_eq!(
        env,
        vec![("HOME".to_string(), "/x".to_string())],
        "the key never reaches the shell"
    );

    // A respawn that names the panel again keeps what the terminal recorded since.
    fs::write(&file, "echo mine\n").unwrap();
    let mut again = vec![(CLASSIC_HISTORY_ENV.to_string(), PANEL.to_string())];
    prepare(Some(&dir), &terminal, &mut again, Some(&home)).unwrap();
    assert_eq!(fs::read_to_string(&file).unwrap(), "echo mine\n");
    // Classic's own file is never changed.
    let classic = cmux_classic_import::history::file(&home, PANEL).unwrap();
    assert_eq!(fs::read_to_string(classic).unwrap(), "echo one\necho two\n");
    let _ = fs::remove_dir_all(root);
}

#[test]
fn a_panel_that_is_not_a_uuid_or_has_no_classic_file_copies_nothing() {
    let root = temp_dir("not-classic");
    let home = root.join("home");
    classic_history(&home, "echo one\n");
    let dir = directory_in(&root);
    for panel in ["../../../etc/passwd", "bbbbbbbb-bbbb-cccc-dddd-eeeeeeeeeeee"] {
        let terminal = TerminalPublicId::random().unwrap();
        let mut env = vec![(CLASSIC_HISTORY_ENV.to_string(), panel.to_string())];
        let file = prepare(Some(&dir), &terminal, &mut env, Some(&home)).unwrap();
        assert!(!file.exists(), "{panel}");
    }
    let _ = fs::remove_dir_all(root);
}

#[test]
fn a_terminal_that_left_the_session_loses_its_file() {
    let root = temp_dir("prune");
    let dir = directory_in(&root);
    let (kept, closed) = (TerminalPublicId::random().unwrap(), TerminalPublicId::random().unwrap());
    for terminal in [&kept, &closed] {
        dir.seed(terminal, b"echo hi\n").unwrap();
    }
    fs::write(root.join(DIRECTORY).join("stray.history"), "x").unwrap();
    let live = HashSet::from([kept.clone()]);
    assert_eq!(dir.remove_unowned(&live), 2);
    assert!(dir.path(&kept).is_file());
    assert!(!dir.path(&closed).exists());
    let _ = fs::remove_dir_all(root);
}

#[test]
fn without_a_session_directory_there_is_no_file() {
    let terminal = TerminalPublicId::random().unwrap();
    assert_eq!(prepare(None, &terminal, &mut Vec::new(), None), None);
}
