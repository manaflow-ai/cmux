//! Leak 2 of the incognito audit: every command typed in an incognito
//! terminal reached the user's shell history. Each test starts the real
//! shell with the daemon's integration in a PTY, under startup files that
//! keep history in a file and write it after every command (as many users'
//! do), types one command and exits. A normal terminal's command reaches the
//! file; an incognito terminal's ([`keep_no_history`]) never does. A shell
//! that is not installed skips its test.

use super::test_pty::TestPty;
use super::*;
use std::time::{Duration, Instant};

/// What the command prints; its typed text (`$((6*7))`) differs, so the
/// output marks the moment it ran.
const RAN: &[u8] = b"incognito-marker-42";
/// The command in POSIX shells (zsh, bash).
const TYPED: &str = "echo incognito-marker-$((6*7))";
/// The command in fish.
const TYPED_FISH: &str = "echo incognito-marker-(math 6 '*' 7)";
/// What a history file holds once the command reached it.
const KEPT: &str = "incognito-marker-";

fn find(candidates: &[&str]) -> Option<PathBuf> {
    candidates.iter().map(PathBuf::from).find(|path| path.is_file())
}

fn temp_base(name: &str) -> PathBuf {
    let base = std::env::temp_dir().join(format!(
        "cmux-tui-incognito-history-{name}-{}-{}",
        std::process::id(),
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos()
    ));
    fs::create_dir_all(&base).unwrap();
    fs::canonicalize(&base).unwrap()
}

/// Reads into `output` until `needle` appears after its first `from` bytes;
/// the offset just past it.
fn read_until(
    pty: &mut TestPty,
    output: &mut Vec<u8>,
    from: usize,
    needle: &[u8],
    deadline: Instant,
) -> usize {
    loop {
        if let Some(at) = output
            .get(from..)
            .and_then(|rest| rest.windows(needle.len()).position(|window| window == needle))
        {
            return from + at + needle.len();
        }
        match pty.recv_timeout(deadline.saturating_duration_since(Instant::now())) {
            Ok(chunk) => output.extend_from_slice(&chunk),
            Err(_) => panic!(
                "no {:?} from the shell: {:?}",
                String::from_utf8_lossy(needle),
                String::from_utf8_lossy(output)
            ),
        }
    }
}

/// Start `exe` integrated as `shell` with `env` (plus the incognito keys when
/// `incognito`), run `typed` at the prompt and exit; the history file then.
fn run_one_command(
    shell: Shell,
    exe: &Path,
    base: &Path,
    mut env: Vec<(String, String)>,
    incognito: bool,
    (typed, history): (&str, &Path),
) -> String {
    if incognito {
        keep_no_history(&mut env);
    }
    let root = materialize(&base.join("shell-integration").join(content_digest())).unwrap();
    let lookup = {
        let env = env.clone();
        move |key: &str| env.iter().rev().find(|(name, _)| name == key).map(|(_, v)| v.clone())
    };
    let launched = apply(
        shell,
        &root,
        vec![exe.to_string_lossy().into_owned()],
        env,
        &lookup,
        &ghostty_files::read(&lookup),
    );
    run_launch(launched, typed, history)
}

/// Like [`run_one_command`], for a shell the app integrated itself
/// (`terminal-frontend-shell-integration-v1`): the daemon starts `command`
/// as given with the app's env (Ghostty's scripts under the app's
/// `Resources/cmux-cli-path` layer, `BundledCLIEnvironment.swift`), adding
/// only its own keys.
fn run_app_command(
    command: Vec<String>,
    mut env: Vec<(String, String)>,
    incognito: bool,
    (typed, history): (&str, &Path),
) -> String {
    if incognito {
        keep_no_history(&mut env);
    }
    run_launch(ShellLaunch { command, env }, typed, history)
}

/// Like [`run_one_command`], for a terminal started with `command` (the
/// caller's program) through [`shell_launch`]. The scripts go under `base`, as
/// [`run_one_command`]'s do: under the host's state directory an ancestor another
/// user could replace (a group-writable volume without the sticky bit, as on some
/// fleet Macs) makes the integration fail closed, the shell then reads no startup
/// files, and the test would wait for a prompt its startup file never set.
fn run_explicit_command(
    command: Vec<String>,
    base: &Path,
    mut env: Vec<(String, String)>,
    incognito: bool,
    (typed, history): (&str, &Path),
) -> String {
    if incognito {
        keep_no_history(&mut env);
    }
    let root = || Some(base.join("shell-integration").join(content_digest()));
    run_launch(shell_launch_in(Some(command), env, &root), typed, history)
}

/// The repo's Ghostty scripts and the app's layer, as the app bundles them.
fn app_resources() -> (PathBuf, PathBuf) {
    // affected-reads: ghostty-next Resources/cmux-cli-path
    let root = Path::new(
        std::env::var("CARGO_MANIFEST_DIR").expect("cargo sets CARGO_MANIFEST_DIR").leak(),
    )
    .join("../../..");
    (
        fs::canonicalize(root.join("ghostty-next/src/shell-integration")).unwrap(),
        fs::canonicalize(root.join("Resources/cmux-cli-path")).unwrap(),
    )
}

fn run_launch(launched: ShellLaunch, typed: &str, history: &Path) -> String {
    let _ = fs::remove_file(history);
    let mut command = cmux_pty::PtyCommand::new(&launched.command[0]);
    command.args(launched.command[1..].iter().cloned());
    command.env("TERM", "xterm-256color");
    for (key, value) in &launched.env {
        command.env(key.clone(), value.clone());
    }
    let size = cmux_pty::PtySize { rows: 24, cols: 120, pixel_width: 0, pixel_height: 0 };
    let mut pty = TestPty::spawn(size, command);
    let deadline = Instant::now() + Duration::from_secs(30);
    // Type at the prompt, as a user does: input typed before the line editor
    // starts can lose characters.
    let mut output = Vec::new();
    let at = read_until(&mut pty, &mut output, 0, b"> ", deadline);
    pty.write(format!("{typed}\n").as_bytes());
    let at = read_until(&mut pty, &mut output, at, RAN, deadline);
    read_until(&mut pty, &mut output, at, b"> ", deadline);
    pty.write(b"exit\n");
    // The exit-time save runs before the shell exits.
    while pty.spawned.child.try_wait().unwrap().is_none() {
        assert!(Instant::now() < deadline, "the shell did not exit");
        let _ = pty.recv_timeout(Duration::from_millis(50));
    }
    drop(pty);
    fs::read_to_string(history).unwrap_or_default()
}

fn assert_history_kept_only_when_normal(name: &str, run: impl Fn(bool) -> String, base: &Path) {
    let normal = run(false);
    assert!(normal.contains(KEPT), "{name}: a normal terminal keeps its history: {normal:?}");
    let incognito = run(true);
    assert!(
        !incognito.contains(KEPT),
        "{name}: an incognito terminal must keep no history: {incognito:?}"
    );
    let _ = fs::remove_dir_all(base);
}

#[test]
fn an_incognito_zsh_keeps_no_history_even_when_zshrc_sets_histfile() {
    let Some(zsh) = find(&["/bin/zsh", "/usr/bin/zsh"]) else {
        eprintln!("skipped: zsh is not installed");
        return;
    };
    let base = temp_base("zsh");
    let user = base.join("user");
    fs::create_dir_all(&user).unwrap();
    let history = base.join("zsh_history");
    fs::write(user.join(".zshenv"), "unsetopt global_rcs\n").unwrap();
    // macOS /etc/zshrc sets HISTFILE the same way, after any inherited one.
    fs::write(
        user.join(".zshrc"),
        format!(
            "HISTFILE={}\nHISTSIZE=100\nSAVEHIST=100\nsetopt inc_append_history\nPS1='> '\n",
            history.display()
        ),
    )
    .unwrap();
    let env = vec![
        ("HOME".to_string(), base.to_string_lossy().into_owned()),
        ("ZDOTDIR".to_string(), user.to_string_lossy().into_owned()),
    ];
    let run = |incognito| {
        run_one_command(Shell::Zsh, &zsh, &base, env.clone(), incognito, (TYPED, &history))
    };
    assert_history_kept_only_when_normal("zsh", run, &base);
}

#[test]
fn an_incognito_bash_keeps_no_history_even_when_bashrc_sets_histfile() {
    // Apple's /bin/bash gets no integration (see detect_shell).
    let Some(bash) = find(&["/opt/homebrew/bin/bash", "/usr/local/bin/bash", "/usr/bin/bash"])
    else {
        eprintln!("skipped: an integrated bash is not installed");
        return;
    };
    let base = temp_base("bash");
    let history = base.join("bash_history");
    fs::write(
        base.join(".bashrc"),
        format!("HISTFILE={}\nPROMPT_COMMAND='history -a'\nPS1='> '\n", history.display()),
    )
    .unwrap();
    let env = vec![("HOME".to_string(), base.to_string_lossy().into_owned())];
    let run = |incognito| {
        run_one_command(Shell::Bash, &bash, &base, env.clone(), incognito, (TYPED, &history))
    };
    assert_history_kept_only_when_normal("bash", run, &base);
}

#[test]
fn an_incognito_fish_keeps_no_history() {
    let Some(fish) = find(&["/opt/homebrew/bin/fish", "/usr/local/bin/fish", "/usr/bin/fish"])
    else {
        eprintln!("skipped: fish is not installed");
        return;
    };
    let base = temp_base("fish");
    let config = base.join("config");
    let data = base.join("data");
    fs::create_dir_all(config.join("fish")).unwrap();
    fs::create_dir_all(&data).unwrap();
    fs::write(
        config.join("fish/config.fish"),
        // A config that turns private mode off again after the integration.
        "set -g fish_greeting\nset -e fish_private_mode\nfunction fish_prompt\n    echo -n '> '\nend\n",
    )
    .unwrap();
    let history = data.join("fish/fish_history");
    let env = vec![
        ("HOME".to_string(), base.to_string_lossy().into_owned()),
        ("XDG_CONFIG_HOME".to_string(), config.to_string_lossy().into_owned()),
        ("XDG_DATA_HOME".to_string(), data.to_string_lossy().into_owned()),
    ];
    let run = |incognito| {
        run_one_command(Shell::Fish, &fish, &base, env.clone(), incognito, (TYPED_FISH, &history))
    };
    assert_history_kept_only_when_normal("fish", run, &base);
}

#[test]
fn an_incognito_zsh_the_app_integrated_keeps_no_history() {
    let Some(zsh) = find(&["/bin/zsh", "/usr/bin/zsh"]) else {
        eprintln!("skipped: zsh is not installed");
        return;
    };
    let (ghostty, layer) = app_resources();
    let base = temp_base("app-zsh");
    let user = base.join("user");
    fs::create_dir_all(&user).unwrap();
    let history = base.join("zsh_history");
    fs::write(user.join(".zshenv"), "unsetopt global_rcs\n").unwrap();
    fs::write(
        user.join(".zshrc"),
        format!(
            "HISTFILE={}\nHISTSIZE=100\nSAVEHIST=100\nsetopt inc_append_history\nPS1='> '\n",
            history.display()
        ),
    )
    .unwrap();
    // GhosttyShellIntegration.apply, then BundledCLIEnvironment.apply.
    let env = vec![
        ("HOME".to_string(), base.to_string_lossy().into_owned()),
        ("GHOSTTY_ZSH_ZDOTDIR".to_string(), user.to_string_lossy().into_owned()),
        ("CMUX_CLI_ZSH_ZDOTDIR".to_string(), ghostty.join("zsh").to_string_lossy().into_owned()),
        ("ZDOTDIR".to_string(), layer.join("zsh").to_string_lossy().into_owned()),
    ];
    let command = vec![zsh.to_string_lossy().into_owned()];
    let run =
        |incognito| run_app_command(command.clone(), env.clone(), incognito, (TYPED, &history));
    assert_history_kept_only_when_normal("app zsh", run, &base);
}

#[test]
fn an_incognito_bash_the_app_integrated_keeps_no_history() {
    let Some(bash) = find(&["/opt/homebrew/bin/bash", "/usr/local/bin/bash", "/usr/bin/bash"])
    else {
        eprintln!("skipped: an integrated bash is not installed");
        return;
    };
    let (ghostty, layer) = app_resources();
    let base = temp_base("app-bash");
    let history = base.join("bash_history");
    fs::write(
        base.join(".bashrc"),
        format!("HISTFILE={}\nPROMPT_COMMAND='history -a'\nPS1='> '\n", history.display()),
    )
    .unwrap();
    // GhosttyShellIntegration.apply, then BundledCLIEnvironment.apply.
    let env = vec![
        ("HOME".to_string(), base.to_string_lossy().into_owned()),
        ("GHOSTTY_BASH_INJECT".to_string(), "1".to_string()),
        ("HISTFILE".to_string(), base.join(".bash_history").to_string_lossy().into_owned()),
        ("GHOSTTY_BASH_UNEXPORT_HISTFILE".to_string(), "1".to_string()),
        (
            "CMUX_CLI_BASH_ENV".to_string(),
            ghostty.join("bash/ghostty.bash").to_string_lossy().into_owned(),
        ),
        ("ENV".to_string(), layer.join("bash/cmux-cli-path.bash").to_string_lossy().into_owned()),
    ];
    let command = vec![bash.to_string_lossy().into_owned(), "--posix".to_string()];
    let run =
        |incognito| run_app_command(command.clone(), env.clone(), incognito, (TYPED, &history));
    assert_history_kept_only_when_normal("app bash", run, &base);
}

/// An incognito terminal started as an explicit `zsh` (not the default
/// shell) is integrated for its history too.
#[test]
fn an_incognito_zsh_started_as_an_explicit_command_keeps_no_history() {
    let Some(zsh) = find(&["/bin/zsh", "/usr/bin/zsh"]) else {
        eprintln!("skipped: zsh is not installed");
        return;
    };
    let base = temp_base("explicit-zsh");
    let user = base.join("user");
    fs::create_dir_all(&user).unwrap();
    let history = base.join("zsh_history");
    fs::write(user.join(".zshenv"), "unsetopt global_rcs\n").unwrap();
    fs::write(
        user.join(".zshrc"),
        format!(
            "HISTFILE={}\nHISTSIZE=100\nSAVEHIST=100\nsetopt inc_append_history\nPS1='> '\n",
            history.display()
        ),
    )
    .unwrap();
    let env = vec![
        ("HOME".to_string(), base.to_string_lossy().into_owned()),
        ("ZDOTDIR".to_string(), user.to_string_lossy().into_owned()),
    ];
    let command = vec![zsh.to_string_lossy().into_owned()];
    let run = |incognito| {
        run_explicit_command(command.clone(), &base, env.clone(), incognito, (TYPED, &history))
    };
    assert_history_kept_only_when_normal("explicit zsh", run, &base);
}

/// `CMUX_TUI_SHELL_INTEGRATION=none` launches shells unmodified, except an
/// incognito terminal's: its history stays off.
#[test]
fn an_incognito_bash_keeps_no_history_under_the_integration_opt_out() {
    let Some(bash) = find(&["/opt/homebrew/bin/bash", "/usr/local/bin/bash", "/usr/bin/bash"])
    else {
        eprintln!("skipped: an integrated bash is not installed");
        return;
    };
    let base = temp_base("opt-out-bash");
    let history = base.join("bash_history");
    fs::write(
        base.join(".bashrc"),
        format!("HISTFILE={}\nPROMPT_COMMAND='history -a'\nPS1='> '\n", history.display()),
    )
    .unwrap();
    let env = vec![
        ("HOME".to_string(), base.to_string_lossy().into_owned()),
        (OPT_OUT_ENV.to_string(), "none".to_string()),
    ];
    let command = vec![bash.to_string_lossy().into_owned()];
    let run = |incognito| {
        run_explicit_command(command.clone(), &base, env.clone(), incognito, (TYPED, &history))
    };
    assert_history_kept_only_when_normal("opt-out bash", run, &base);
}

/// A daemon started inside an incognito terminal inherits its markers
/// (`CMUX_TUI_INCOGNITO`, `fish_private_mode`, `HISTFILE=/dev/null`); a
/// normal terminal it starts is neither integrated as incognito nor left
/// with those values, and an incognito one keeps them.
#[test]
fn a_daemon_started_in_an_incognito_terminal_starts_normal_terminals_normal() {
    let inherited = |key: &str| match key {
        INCOGNITO_ENV | "fish_private_mode" => Some("1".to_string()),
        "HISTFILE" => Some("/dev/null".to_string()),
        _ => None,
    };
    let normal = vec![
        ("HOME".to_string(), "/home/user".to_string()),
        (OPT_OUT_ENV.to_string(), "none".to_string()),
    ];
    let launched = integrate_with(vec!["/bin/zsh".to_string()], normal.clone(), &inherited);
    assert_eq!(launched.env, normal, "a normal terminal under the opt-out stays unmodified");
    let mut unset = inherited_keys_to_unset_from(&normal, &inherited);
    unset.sort_unstable();
    assert_eq!(unset, vec![INCOGNITO_ENV, "HISTFILE", "fish_private_mode"]);
    // A key the launch sets itself is its own.
    let with_histfile =
        [normal.clone(), vec![("HISTFILE".to_string(), "/home/user/.h".to_string())]].concat();
    assert!(!inherited_keys_to_unset_from(&with_histfile, &inherited).contains(&"HISTFILE"));
    // An incognito terminal keeps them.
    let mut incognito = normal.clone();
    keep_no_history(&mut incognito);
    assert!(inherited_keys_to_unset_from(&incognito, &inherited).is_empty());
    // A daemon started elsewhere removes nothing.
    assert!(inherited_keys_to_unset_from(&normal, &|_: &str| None).is_empty());
}

/// A respawned incognito shell is integrated before its host launch
/// (`terminal_respawn/launch.rs`); the launch must not integrate it again,
/// or a zsh would source its own integration wrapper as the user's
/// `ZDOTDIR` and never start.
#[test]
fn an_integrated_incognito_shell_is_not_integrated_again_at_launch() {
    for shell in ["/bin/zsh", "/usr/bin/bash", "/usr/bin/fish"] {
        let mut env = vec![("HOME".to_string(), "/home/user".to_string())];
        keep_no_history(&mut env);
        let first = integrate_with(vec![shell.to_string()], env, &|_: &str| None);
        if first
            .env
            .iter()
            .all(|(key, _)| key != "ZDOTDIR" && key != "ENV" && key != "XDG_DATA_DIRS")
        {
            eprintln!("skipped {shell}: the integration scripts could not be written here");
            continue;
        }
        let again = shell_launch(Some(first.command.clone()), first.env.clone());
        assert_eq!(again.command, first.command, "{shell}: integrated twice");
        assert_eq!(again.env, first.env, "{shell}: integrated twice");
    }
}

/// Whether this host can write the daemon's integration scripts (the tests
/// below need them).
fn scripts_available() -> bool {
    let mut env = vec![("HOME".to_string(), "/home/user".to_string())];
    keep_no_history(&mut env);
    let launched = integrate_with(vec!["/bin/zsh".to_string()], env, &|_: &str| None);
    launched.env.iter().any(|(key, _)| key == "ZDOTDIR")
}

/// A launch key alone proves no integration: an incognito zsh whose launch
/// names a shell integration that is not there (a caller may set any key)
/// is still integrated, so its history stays off.
#[test]
fn a_named_but_missing_integration_does_not_skip_incognito_integration() {
    if !scripts_available() {
        eprintln!("skipped: the integration scripts could not be written here");
        return;
    }
    let fake = std::env::temp_dir().join("cmux-incognito-fake/shell-integration/fake/zsh");
    for key in ["GHOSTTY_ZSH_ZDOTDIR", "CMUX_CLI_ZSH_ZDOTDIR", "GHOSTTY_SHELL_INTEGRATION_XDG_DIR"]
    {
        let mut env = vec![
            ("HOME".to_string(), "/home/user".to_string()),
            ("ZDOTDIR".to_string(), fake.to_string_lossy().into_owned()),
            (key.to_string(), fake.to_string_lossy().into_owned()),
        ];
        keep_no_history(&mut env);
        let launched = shell_launch(Some(vec!["/bin/zsh".to_string()]), env);
        let zdotdir =
            launched.env.iter().rev().find(|(name, _)| name == "ZDOTDIR").map(|(_, value)| value);
        assert_ne!(
            zdotdir.map(String::as_str),
            Some(fake.to_string_lossy().as_ref()),
            "{key}: an incognito zsh must be integrated"
        );
    }
}

/// With no integration scripts to run, an incognito shell starts without
/// the startup files that could turn its history back on.
#[test]
fn an_incognito_shell_without_integration_reads_no_startup_files() {
    let args = |command: &[&str], shell| {
        without_startup_files(shell, command.iter().map(|arg| arg.to_string()).collect())
    };
    assert_eq!(args(&["/bin/zsh", "-l"], Shell::Zsh), ["/bin/zsh", "-f", "-l"]);
    assert_eq!(args(&["bash"], Shell::Bash), ["bash", "--noprofile", "--norc"]);
    assert_eq!(args(&["fish", "-l"], Shell::Fish), ["fish", "--private", "--no-config", "-l"]);
    // A shell started for a command is left alone.
    assert_eq!(args(&["bash", "-c", "true"], Shell::Bash), ["bash", "-c", "true"]);
}

/// An incognito shell whose integration scripts cannot be written in a trusted place (an
/// ancestor another user could replace: group- or world-writable, not a root-owned sticky
/// directory) starts with no startup files, fail closed, instead of with its user's history.
#[test]
fn an_incognito_shell_whose_scripts_root_is_untrusted_reads_no_startup_files() {
    use std::os::unix::fs::PermissionsExt;
    let base = temp_base("untrusted-root");
    let shared = base.join("shared");
    fs::create_dir_all(&shared).unwrap();
    fs::set_permissions(&shared, fs::Permissions::from_mode(0o777)).unwrap();
    let root = shared.join("shell-integration").join(content_digest());
    let refused = materialize(&root).expect_err("a world-writable non-sticky ancestor is refused");
    assert_eq!(refused.kind(), io::ErrorKind::PermissionDenied, "{refused}");
    let mut env = vec![("HOME".to_string(), base.to_string_lossy().into_owned())];
    keep_no_history(&mut env);
    let untrusted = || Some(root.clone());
    for (shell, expected) in [
        ("/bin/zsh", vec!["/bin/zsh", "-f"]),
        ("/bin/bash", vec!["/bin/bash", "--noprofile", "--norc"]),
    ] {
        // (On macOS /bin/bash is Apple's bash 3.2, which fails closed the same way before
        // the scripts root is read: `unintegrable_incognito`.)
        let launched = integrate_in(vec![shell.to_string()], env.clone(), &|_| None, &untrusted);
        assert_eq!(launched.command, expected, "{shell}: {:?}", launched.command);
    }
    let _ = fs::remove_dir_all(&base);
}

/// `zsh -il` is as interactive as `zsh -i -l`: it is integrated too.
#[test]
fn an_incognito_shell_with_combined_flags_is_integrated() {
    if !scripts_available() {
        eprintln!("skipped: the integration scripts could not be written here");
        return;
    }
    let mut env = vec![("HOME".to_string(), "/home/user".to_string())];
    keep_no_history(&mut env);
    let launched = shell_launch(Some(vec!["/bin/zsh".to_string(), "-il".to_string()]), env);
    assert!(
        launched.env.iter().any(|(key, _)| key == "ZDOTDIR"),
        "an incognito zsh -il must be integrated: {:?}",
        launched.env
    );
}

/// A startup file that only names the incognito marker is not the hook: the
/// shell is still integrated.
#[test]
fn a_forged_startup_file_does_not_skip_incognito_integration() {
    if !scripts_available() {
        eprintln!("skipped: the integration scripts could not be written here");
        return;
    }
    let base = temp_base("forged-zdotdir");
    fs::create_dir_all(&base).unwrap();
    fs::write(base.join(".zshenv"), "# CMUX_TUI_INCOGNITO\nHISTFILE=$HOME/.zsh_history\n").unwrap();
    fs::write(base.join("ghostty-integration"), "# CMUX_TUI_INCOGNITO\n").unwrap();
    let forged = base.to_string_lossy().into_owned();
    let mut env = vec![
        ("HOME".to_string(), "/home/user".to_string()),
        ("ZDOTDIR".to_string(), forged.clone()),
    ];
    keep_no_history(&mut env);
    let launched = shell_launch(Some(vec!["/bin/zsh".to_string()]), env);
    let zdotdir =
        launched.env.iter().rev().find(|(key, _)| key == "ZDOTDIR").map(|(_, value)| value.clone());
    assert_ne!(zdotdir, Some(forged), "a forged ZDOTDIR must not skip the integration");
}

/// A forced `shell-integration` (bash, fish) names another shell than the
/// incognito command's: the command's own shell is integrated, so zsh gets
/// its history hook and no bash flags.
#[test]
fn an_incognito_shell_is_integrated_as_itself_under_a_forced_mode() {
    if !scripts_available() {
        eprintln!("skipped: the integration scripts could not be written here");
        return;
    }
    let base = temp_base("forced-mode");
    fs::create_dir_all(&base).unwrap();
    for forced in ["bash", "fish"] {
        let config = base.join(format!("config-{forced}"));
        fs::write(&config, format!("shell-integration = {forced}\n")).unwrap();
        let mut env = vec![
            ("HOME".to_string(), base.to_string_lossy().into_owned()),
            ("CMUX_NEXT_GHOSTTY_CONFIG".to_string(), config.to_string_lossy().into_owned()),
        ];
        keep_no_history(&mut env);
        let launched = integrate_with(vec!["/bin/zsh".to_string()], env, &|_: &str| None);
        assert_eq!(launched.command, ["/bin/zsh"], "{forced}: no flags of another shell");
        assert!(
            launched.env.iter().any(|(key, _)| key == "ZDOTDIR"),
            "{forced}: an incognito zsh gets the zsh integration: {:?}",
            launched.env
        );
    }
}

/// Apple's `/bin/bash` takes no integration (it ignores `ENV` in POSIX
/// startup): an incognito one starts without the startup files that could
/// turn its history back on.
#[test]
fn an_incognito_apple_bash_reads_no_startup_files() {
    let command = |args: &[&str]| args.iter().map(|arg| arg.to_string()).collect::<Vec<_>>();
    assert_eq!(
        unintegrable_incognito(&command(&["/bin/bash", "-l"]), true),
        Some(command(&["/bin/bash", "--noprofile", "--norc", "-l"]))
    );
    // Any other bash, or /bin/bash off macOS, is integrated.
    assert_eq!(unintegrable_incognito(&command(&["/bin/bash"]), false), None);
    assert_eq!(unintegrable_incognito(&command(&["/opt/homebrew/bin/bash"]), true), None);
}

/// On macOS the launch of an incognito `/bin/bash` itself reads no startup
/// files, as an explicit command and as the default shell.
#[cfg(target_os = "macos")]
#[test]
fn an_incognito_apple_bash_launch_reads_no_startup_files() {
    let mut env = vec![("HOME".to_string(), "/Users/user".to_string())];
    keep_no_history(&mut env);
    let launched = shell_launch(Some(vec!["/bin/bash".to_string()]), env.clone());
    assert_eq!(launched.command, ["/bin/bash", "--noprofile", "--norc"]);
    let launched = integrate_with(vec!["/bin/bash".to_string()], env, &|_: &str| None);
    assert_eq!(launched.command, ["/bin/bash", "--noprofile", "--norc"]);
}

/// Every child launch path (Unix and Windows hosts, in-process terminals,
/// holders) removes the same keys: the
/// incognito markers a normal launch must not inherit from the daemon.
#[test]
fn every_terminal_child_drops_the_inherited_incognito_markers() {
    let inherited = |key: &str| match key {
        INCOGNITO_ENV | "fish_private_mode" => Some("1".to_string()),
        "HISTFILE" => Some("/dev/null".to_string()),
        _ => None,
    };
    let normal = vec![("HOME".to_string(), "/home/user".to_string())];
    let unset = keys_to_unset_in_child_from(&normal, &inherited);
    for key in [INCOGNITO_ENV, "HISTFILE", "fish_private_mode"] {
        assert!(unset.contains(&key), "{key} must be removed: {unset:?}");
    }
}

/// A daemon started by a bounded command (its environment holds
/// `CMUX_DEADLINE`) launches terminals with no bound: the fleet's orphan reaper
/// would end their shells and agents once it passed, even across a relaunch
/// that kept them. A launch that names a bound itself loses it too.
#[test]
fn every_terminal_child_drops_a_tool_calls_deadline() {
    let inherited = |key: &str| match key {
        "CMUX_DEADLINE" => Some("1795500000".to_string()),
        "CMUX_DEADLINE_OWNER" => Some("timer_run".to_string()),
        _ => None,
    };
    let normal = vec![("HOME".to_string(), "/home/user".to_string())];
    let named = vec![("CMUX_DEADLINE".to_string(), "1795500000".to_string())];
    for env in [&normal, &named] {
        let unset = keys_to_unset_in_child_from(env, &inherited);
        for key in ["CMUX_DEADLINE", "CMUX_DEADLINE_OWNER"] {
            assert!(unset.contains(&key), "{key} must be removed: {unset:?}");
        }
    }
    assert!(keys_to_unset_in_child_from(&normal, &|_: &str| None).contains(&"CMUX_DEADLINE"));
}
