use super::*;

/// The holder starts the frontend's login shell and keeps the recorded argv.
#[cfg(target_os = "macos")]
#[test]
fn a_marked_frontend_shell_starts_in_login_mode() {
    let shell = vec!["/bin/zsh".to_string()];
    let opts = SurfaceOptions {
        command: Some(shell.clone()),
        extra_env: vec![(crate::login_shell::MARKER.to_string(), "1".to_string())],
        ..SurfaceOptions::default()
    };
    let command = holder_command(&opts);
    assert_eq!(command.spawn_argv.first().map(String::as_str), Some("/bin/bash"));
    assert!(command.spawn_argv.get(5).is_some_and(|script| script.contains("exec -l")));
    assert_eq!(command.spawn_argv.last(), Some(&"/bin/zsh".to_string()));
    assert_eq!(command.argv, shell, "the recorded command stays the shell's");
    let marker = format!("{}=", crate::login_shell::MARKER);
    assert!(
        !command.env.iter().any(|entry| entry.starts_with(marker.as_bytes())),
        "the marker must not reach the shell"
    );
}

/// `echo $TERM_PROGRAM` in a cmux terminal says `cmux`, with cmux's own
/// version, whatever Ghostty identity the daemon inherited (a Cloud
/// daemon starts with `TERM_PROGRAM=ghostty` and a Ghostty version) or an
/// older app passed in the launch env.
#[test]
fn holder_children_identify_as_cmux() {
    let launch = crate::shell_integration::ShellLaunch {
        command: vec!["/bin/zsh".to_string()],
        env: vec![
            ("TERM_PROGRAM".to_string(), "ghostty".to_string()),
            ("TERM_PROGRAM_VERSION".to_string(), "1.3.2".to_string()),
        ],
    };
    let inherited = BTreeMap::from([
        (OsString::from("TERM_PROGRAM"), OsString::from("ghostty")),
        (OsString::from("TERM_PROGRAM_VERSION"), OsString::from("1.3.2")),
    ]);

    let environment = holder_environment(&launch, &SurfaceOptions::default(), inherited);

    assert_eq!(environment.get(OsStr::new("TERM_PROGRAM")), Some(&OsString::from("cmux")));
    assert_eq!(
        environment.get(OsStr::new("TERM_PROGRAM_VERSION")),
        Some(&OsString::from(env!("CARGO_PKG_VERSION")))
    );
    assert_eq!(environment.get(OsStr::new("COLORTERM")), Some(&OsString::from("truecolor")));
}
