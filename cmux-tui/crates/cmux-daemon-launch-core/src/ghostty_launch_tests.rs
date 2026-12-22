use super::*;
use crate::fs::FakeFs;
use crate::shell_integration::{BundledCli, Integration};

fn fake(executables: &[&str], dirs: &[&str]) -> Fs {
    Fs::Fake(FakeFs {
        executables: executables.iter().map(|s| s.to_string()).collect(),
        dirs: dirs.iter().map(|s| s.to_string()).collect(),
        ..FakeFs::default()
    })
}

fn env(pairs: &[(&str, &str)]) -> Env {
    pairs.iter().map(|(k, v)| (k.to_string(), v.to_string())).collect()
}

fn launch(text: &str) -> Launch {
    Launch { settings: Settings::from_config_texts(&[text]), config_files: None }
}

fn ghostty_integration() -> Integration {
    Integration {
        mode: Default::default(),
        features: 0,
        cursor_blink: None,
        resources_directory: Some("/R/ghostty".into()),
        ghostty_binary: None,
    }
}

/// `terminal_env::spawn` for `launch`, login `SHELL=/bin/zsh` and
/// `PATH=/opt/homebrew/bin:/usr/bin`, with Ghostty's integration.
fn spawn(launch: Option<&Launch>, fs: &Fs) -> Env {
    let login = env(&[("SHELL", "/bin/zsh"), ("PATH", "/opt/homebrew/bin:/usr/bin")]);
    crate::terminal_env::spawn(
        Some(&login),
        &Env::new(),
        &Env::new(),
        "xterm-256color",
        Some(&ghostty_integration()),
        None,
        launch,
        "/h",
        fs,
    )
}

fn argv(env: &Env) -> Option<Vec<String>> {
    env.get(ARGV_KEY).map(|json| serde_json::from_str(json).unwrap())
}

#[test]
fn settings_follow_ghosttys_repeatable_and_reset_rules() {
    let settings = Settings::from_config_texts(&[
        "command = /bin/zsh\nenv = A=1\nenv = B=2\nfont-size = 12\n",
        "# a later file wins\ncommand = \"direct:nvim foo\"\nenv = B=\nenv = C = 3\n",
    ]);
    assert_eq!(settings.command.as_deref(), Some("direct:nvim foo"));
    assert_eq!(settings.env, env(&[("A", "1"), ("C", "3")]));
    // An empty value resets: the whole env map, and the command.
    let reset = Settings::from_config_texts(&["env = A=1\ncommand = fish\n", "env =\ncommand =\n"]);
    assert_eq!(reset, Settings::default());
}

#[test]
fn commands_parse_with_ghosttys_prefixes() {
    assert_eq!(
        Command::parse("direct:nvim  foo"),
        Some(Command::Direct(vec!["nvim".into(), "foo".into()]))
    );
    assert_eq!(Command::parse("shell:fish"), Some(Command::Shell("fish".into())));
    assert_eq!(Command::parse(" fish -l "), Some(Command::Shell("fish -l".into())));
    // An unknown prefix is part of a shell line.
    assert_eq!(Command::parse("env:x"), Some(Command::Shell("env:x".into())));
    assert_eq!(Command::parse("direct:"), None);
    assert_eq!(Command::Shell("echo $HOME".into()).argv(), vec!["/bin/sh", "-c", "echo $HOME"]);
    assert_eq!(Command::Shell("echo $HOME".into()).plain_words(), None);
}

/// No `command`: the daemon picks the default shell as before, integrated.
#[test]
fn without_a_command_the_default_shell_runs() {
    let fs = fake(&[], &["/R/ghostty/shell-integration/zsh"]);
    for launch in [None, Some(launch("font-size = 12"))] {
        let spawned = spawn(launch.as_ref(), &fs);
        assert_eq!(spawned["SHELL"], "/bin/zsh");
        assert_eq!(spawned["ZDOTDIR"], "/R/ghostty/shell-integration/zsh");
        assert!(!spawned.contains_key(ARGV_KEY));
    }
}

/// `command = /opt/homebrew/bin/fish`: the terminal runs fish, `SHELL` is
/// fish, and Ghostty's integration for fish applies instead of zsh's.
#[test]
fn a_configured_shell_is_the_terminals_shell_and_gets_its_integration() {
    let fs = fake(&["/opt/homebrew/bin/fish"], &["/R/ghostty/shell-integration"]);
    let spawned = spawn(Some(&launch("command = /opt/homebrew/bin/fish")), &fs);
    assert_eq!(spawned["SHELL"], "/opt/homebrew/bin/fish");
    assert!(spawned["XDG_DATA_DIRS"].starts_with("/R/ghostty/shell-integration:"), "{spawned:?}");
    assert!(!spawned.contains_key("ZDOTDIR"), "zsh's integration does not apply to fish");
    assert_eq!(argv(&spawned), Some(vec!["/opt/homebrew/bin/fish".into()]));
}

/// A shell named with arguments is found on the login `PATH` and keeps them;
/// bash gets Ghostty's `--posix` first, as `setupBash` builds it.
#[test]
fn a_configured_shell_with_arguments_keeps_them() {
    let fs = fake(&["/opt/homebrew/bin/fish"], &[]);
    let spawned = spawn(Some(&launch("command = fish --login")), &fs);
    assert_eq!(argv(&spawned), Some(vec!["/opt/homebrew/bin/fish".into(), "--login".into()]));
    let fs = fake(&["/opt/homebrew/bin/bash"], &["/R/ghostty/shell-integration/bash"]);
    let spawned = spawn(Some(&launch("command = /opt/homebrew/bin/bash -l")), &fs);
    assert_eq!(
        argv(&spawned),
        Some(vec!["/opt/homebrew/bin/bash".into(), "--posix".into(), "-l".into()])
    );
}

/// A command that is not a shell runs as Ghostty runs it, with no integration;
/// a direct one is found on the terminal's `PATH`.
#[test]
fn a_configured_program_runs_as_ghostty_runs_it() {
    let fs = fake(&["/opt/homebrew/bin/htop"], &["/R/ghostty/shell-integration/zsh"]);
    let spawned = spawn(Some(&launch("command = htop -d 5 | cat")), &fs);
    assert_eq!(argv(&spawned), Some(vec!["/bin/sh".into(), "-c".into(), "htop -d 5 | cat".into()]));
    assert_eq!(spawned["SHELL"], "/bin/zsh");
    assert!(!spawned.contains_key("ZDOTDIR"));
    let spawned = spawn(Some(&launch("command = direct:htop -d 5")), &fs);
    assert_eq!(
        argv(&spawned),
        Some(vec!["/opt/homebrew/bin/htop".into(), "-d".into(), "5".into()])
    );
}

/// A shell, a path or a direct program that is not an executable here falls
/// back to the default shell rather than a terminal that exits at once.
#[test]
fn a_missing_program_falls_back_to_the_default_shell() {
    let fs = fake(&[], &["/R/ghostty/shell-integration/zsh"]);
    for text in [
        "command = /opt/homebrew/bin/fish",
        "command = fish -l",
        "command = direct:nosuchprogram",
        "command = direct:",
        "command = /nope/bin/thing --flag",
    ] {
        let spawned = spawn(Some(&launch(text)), &fs);
        assert!(!spawned.contains_key(ARGV_KEY), "{text}: {spawned:?}");
        assert_eq!(spawned["SHELL"], "/bin/zsh", "{text}");
        assert_eq!(spawned["ZDOTDIR"], "/R/ghostty/shell-integration/zsh", "{text}");
    }
}

/// The user's `env` reaches the terminal, but cmux's own keys win and the
/// bundled `cmux` stays first on a user `PATH`.
#[test]
fn user_env_applies_but_cmux_keys_win() {
    let fs = fake(&["/A/bin/cmux"], &[]);
    let overrides = env(&[("CMUX_SURFACE_ID", "s"), ("TERM_PROGRAM", "cmux")]);
    let launch = launch(
        "env = FOO=bar\nenv = TERM=dumb\nenv = CMUX_SURFACE_ID=x\nenv = TERM_PROGRAM=other\nenv = PATH=/mine",
    );
    let cli = BundledCli { bin_directory: "/A/bin".into(), path_integration: None };
    let spawned = crate::terminal_env::spawn(
        Some(&Env::new()),
        &Env::new(),
        &overrides,
        "xterm-256color",
        None,
        Some(&cli),
        Some(&launch),
        "/h",
        &fs,
    );
    assert_eq!(spawned["FOO"], "bar");
    assert_eq!(spawned["TERM"], "xterm-256color");
    assert_eq!(spawned["CMUX_SURFACE_ID"], "s");
    assert_eq!(spawned["TERM_PROGRAM"], "cmux");
    assert_eq!(spawned["PATH"], "/A/bin:/mine");
    assert!(!spawned.contains_key(ARGV_KEY));
}

/// The op the app calls reads the settings from the config files it names.
#[test]
fn the_spawn_op_reads_the_launch_from_config_files() {
    let dir = std::env::temp_dir().join(format!("cmux-ghostty-launch-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let file = dir.join("config");
    std::fs::write(&file, "command = /bin/sh -l\nenv = FROM_CONFIG=1\n").unwrap();
    let request = serde_json::json!({
        "login": {"SHELL": "/bin/zsh"},
        "home": "/h",
        "launch": {"configFiles": [file.to_string_lossy()]},
        "fs": {"executables": ["/bin/sh"]},
    });
    let spawned = crate::ops::call("terminal_spawn_environment", &request).unwrap();
    let _ = std::fs::remove_dir_all(&dir);
    assert_eq!(spawned["FROM_CONFIG"], "1");
    assert_eq!(spawned[ARGV_KEY], r#"["/bin/sh","-c","/bin/sh -l"]"#);
}
