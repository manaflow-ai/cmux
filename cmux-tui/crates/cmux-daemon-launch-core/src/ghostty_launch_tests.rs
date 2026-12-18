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

fn launch(text: &str, first: bool) -> Launch {
    Launch { settings: Settings::from_config_texts(&[text]), first, config_files: None }
}

fn argv(env: &Env) -> Option<Vec<String>> {
    env.get(ARGV_KEY).map(|json| serde_json::from_str(json).unwrap())
}

#[test]
fn settings_follow_ghosttys_repeatable_and_reset_rules() {
    let settings = Settings::from_config_texts(&[
        "command = /bin/zsh\nenv = A=1\nenv = B=2\ninput = raw:one\n",
        "# later file wins\ncommand = \"direct:nvim foo\"\nenv = B=\nenv = C = 3\ninput = path:/x\nwait-after-command = true\n",
    ]);
    assert_eq!(settings.command.as_deref(), Some("direct:nvim foo"));
    assert_eq!(settings.env, env(&[("A", "1"), ("C", "3")]));
    assert_eq!(settings.input, vec!["raw:one".to_string(), "path:/x".to_string()]);
    assert!(settings.wait_after_command);
    // An empty value resets: the whole env map, the input list, a command.
    let reset = Settings::from_config_texts(&[
        "env = A=1\ninput = x\ncommand = fish\n",
        "env =\ninput =\ncommand =\n",
    ]);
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

/// `command = /opt/homebrew/bin/fish`: the terminal runs fish, `SHELL` is
/// fish, and Ghostty's integration (fish: `XDG_DATA_DIRS`) applies to it.
#[test]
fn a_configured_shell_is_the_terminals_shell_and_gets_the_integration() {
    let fs = fake(&["/opt/homebrew/bin/fish"], &["/R/ghostty/shell-integration"]);
    let integration = Integration {
        mode: Default::default(),
        features: 0,
        cursor_blink: None,
        resources_directory: Some("/R/ghostty".into()),
        ghostty_binary: None,
    };
    let login = env(&[("SHELL", "/bin/zsh"), ("PATH", "/opt/homebrew/bin:/usr/bin")]);
    let launch = launch("command = fish --login", false);
    let spawned = crate::terminal_env::spawn(
        Some(&login),
        &Env::new(),
        &Env::new(),
        "xterm-256color",
        Some(&integration),
        None,
        Some(&launch),
        "/h",
        &fs,
    );
    assert_eq!(spawned["SHELL"], "/opt/homebrew/bin/fish");
    assert!(spawned["XDG_DATA_DIRS"].starts_with("/R/ghostty/shell-integration:"), "{spawned:?}");
    assert!(!spawned.contains_key("ZDOTDIR"), "zsh's integration does not apply to fish");
    assert_eq!(argv(&spawned), Some(vec!["/opt/homebrew/bin/fish".into(), "--login".into()]));
}

/// bash through `command` gets `--posix` first, as Ghostty's `setupBash` builds it.
#[test]
fn a_configured_bash_gets_the_integration_arguments() {
    let fs = fake(&["/opt/homebrew/bin/bash"], &["/R/ghostty/shell-integration/bash"]);
    let integration = Integration {
        mode: Default::default(),
        features: 0,
        cursor_blink: None,
        resources_directory: Some("/R/ghostty".into()),
        ghostty_binary: None,
    };
    let launch = launch("command = /opt/homebrew/bin/bash -l", false);
    let spawned = crate::terminal_env::spawn(
        Some(&env(&[("SHELL", "/bin/zsh")])),
        &Env::new(),
        &Env::new(),
        "xterm-256color",
        Some(&integration),
        None,
        Some(&launch),
        "/h",
        &fs,
    );
    assert_eq!(
        argv(&spawned),
        Some(vec!["/opt/homebrew/bin/bash".into(), "--posix".into(), "-l".into()])
    );
}

/// A command that is not a shell runs as Ghostty runs it, with no integration for it.
#[test]
fn a_configured_program_runs_under_sh_without_integration() {
    let fs = fake(&[], &["/R/ghostty/shell-integration/zsh"]);
    let integration = Integration {
        mode: Default::default(),
        features: 0,
        cursor_blink: None,
        resources_directory: Some("/R/ghostty".into()),
        ghostty_binary: None,
    };
    let launch = launch("command = htop -d 5 | cat", false);
    let spawned = crate::terminal_env::spawn(
        Some(&env(&[("SHELL", "/bin/zsh")])),
        &Env::new(),
        &Env::new(),
        "xterm-256color",
        Some(&integration),
        None,
        Some(&launch),
        "/h",
        &fs,
    );
    assert_eq!(argv(&spawned), Some(vec!["/bin/sh".into(), "-c".into(), "htop -d 5 | cat".into()]));
    assert_eq!(spawned["SHELL"], "/bin/zsh");
    assert!(!spawned.contains_key("ZDOTDIR"));
}

#[test]
fn initial_command_applies_to_the_first_terminal_only() {
    let text = "command = direct:/bin/zsh\ninitial-command = direct:/usr/bin/top";
    assert_eq!(launch(text, true).command(), Some(Command::Direct(vec!["/usr/bin/top".into()])));
    assert_eq!(launch(text, false).command(), Some(Command::Direct(vec!["/bin/zsh".into()])));
    // Without an initial-command the first terminal runs `command`.
    assert_eq!(
        launch("command = direct:/bin/zsh", true).command(),
        Some(Command::Direct(vec!["/bin/zsh".into()]))
    );
}

/// The user's `env` applies, but cmux's own keys win as classic protected
/// them, and the bundled `cmux` stays first on a user `PATH`.
#[test]
fn user_env_applies_but_cmux_keys_win() {
    let fs = fake(&["/A/bin/cmux"], &[]);
    let overrides = env(&[("CMUX_SURFACE_ID", "s"), ("TERM_PROGRAM", "cmux")]);
    let launch = launch(
        "env = FOO=bar\nenv = TERM=dumb\nenv = CMUX_SURFACE_ID=x\nenv = TERM_PROGRAM=other\nenv = PATH=/mine",
        false,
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
    // No command and no wait: the daemon picks the shell as before.
    assert!(!spawned.contains_key(ARGV_KEY));
}

#[test]
fn wait_after_command_wraps_the_shell_and_keeps_its_login_start() {
    let launch = launch("wait-after-command = true", false);
    let spawned = crate::terminal_env::spawn(
        Some(&env(&[("SHELL", "/bin/zsh")])),
        &Env::new(),
        &Env::new(),
        "xterm-256color",
        None,
        None,
        Some(&launch),
        "/h",
        &fake(&[], &[]),
    );
    let argv = argv(&spawned).unwrap();
    assert_eq!(&argv[..4], ["/bin/bash", "--noprofile", "--norc", "-c"]);
    assert!(
        argv[4].starts_with("(exec -l \"$@\");") && argv[4].contains(EXITED_LINE),
        "{}",
        argv[4]
    );
    assert_eq!(&argv[5..], ["cmux-wait-after-command", "/bin/zsh"]);
    // A program that is not a shell runs as is under the wrapper.
    assert_eq!(
        &wait_wrapper(vec!["/bin/sh".into(), "-c".into(), "make".into()], false)[4][..5],
        "\"$@\";"
    );
}

/// The wrapper really runs the program, prints Ghostty's line and ends on one key.
#[cfg(unix)]
#[test]
fn the_wait_wrapper_runs_the_program_and_waits_for_a_key() {
    use std::io::Write;
    let argv = wait_wrapper(vec!["/bin/echo".into(), "ran".into()], false);
    let mut child = std::process::Command::new(&argv[0])
        .args(&argv[1..])
        .stdin(std::process::Stdio::piped())
        .stdout(std::process::Stdio::piped())
        .spawn()
        .unwrap();
    child.stdin.take().unwrap().write_all(b"q").unwrap();
    let output = child.wait_with_output().unwrap();
    let text = String::from_utf8(output.stdout).unwrap();
    assert!(text.starts_with("ran\n") && text.ends_with(EXITED_LINE), "{text:?}");
}

#[test]
fn input_concatenates_raw_and_path_sources_once() {
    let dir = std::env::temp_dir().join(format!("cmux-ghostty-input-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let file = dir.join("input.txt");
    std::fs::write(&file, "from file\n").unwrap();
    let sources = vec![
        "raw:cd /tmp\\n".to_string(),
        format!("path:{}", file.display()),
        "ls\\x0d".to_string(),
    ];
    assert_eq!(input_bytes(&sources, "/h").unwrap(), b"cd /tmp\nfrom file\nls\r");
    // A missing source sends none of the input.
    let missing = vec!["raw:a".to_string(), "path:/definitely/missing".to_string()];
    assert_eq!(input_bytes(&missing, "/h"), None);
    // The bytes ride in the env, base64.
    let launch = launch(&format!("input = raw:hi\\n\ninput = path:{}", file.display()), false);
    let spawned = crate::terminal_env::spawn(
        Some(&Env::new()),
        &Env::new(),
        &Env::new(),
        "xterm-256color",
        None,
        None,
        Some(&launch),
        "/h",
        &fake(&[], &[]),
    );
    assert_eq!(spawned[INPUT_KEY], base64(b"hi\nfrom file\n"));
    std::fs::remove_dir_all(&dir).unwrap();
}

#[test]
fn zig_escapes_and_base64_match_their_specs() {
    assert_eq!(zig_string(r"a\tb\u{1F600}\\").unwrap(), "a\tb\u{1F600}\\".as_bytes());
    assert_eq!(zig_string(r"bad\q"), None);
    assert_eq!(base64(b""), "");
    assert_eq!(base64(b"f"), "Zg==");
    assert_eq!(base64(b"fo"), "Zm8=");
    assert_eq!(base64(b"foo"), "Zm9v");
}

/// The app sends its loaded files; the settings come from them, in order.
#[test]
fn a_launch_reads_its_settings_from_the_config_files() {
    let dir = std::env::temp_dir().join(format!("cmux-ghostty-files-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let own = dir.join("config");
    let classic = dir.join("classic-ghostty.config");
    std::fs::write(&own, "command = /bin/zsh\nenv = A=1\n").unwrap();
    std::fs::write(&classic, "command = direct:/bin/bash\n").unwrap();
    let request = serde_json::json!({
        "first": true,
        "configFiles": [own.to_string_lossy(), classic.to_string_lossy(), "/missing"],
    });
    let launch: Launch = serde_json::from_value(request).unwrap();
    let resolved = launch.resolved();
    assert!(resolved.first);
    assert_eq!(resolved.settings.command.as_deref(), Some("direct:/bin/bash"));
    assert_eq!(resolved.settings.env, env(&[("A", "1")]));
    let op = crate::ops::call(
        "ghostty_launch_settings",
        &serde_json::json!({"configFiles": [own.to_string_lossy()]}),
    )
    .unwrap();
    assert_eq!(
        op,
        serde_json::json!({"command": "/bin/zsh", "env": {"A": "1"}, "waitAfterCommand": false})
    );
    std::fs::remove_dir_all(&dir).unwrap();
}
