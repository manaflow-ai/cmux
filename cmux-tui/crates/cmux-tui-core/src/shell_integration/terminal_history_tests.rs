//! Each terminal's own history (`crate::terminal_history`) through the
//! daemon's integration in a real shell on a PTY: a command typed in one
//! terminal comes back with Up after its shell starts again, another
//! terminal's does not, the global HISTFILE still gets every command, and an
//! incognito terminal or a user who turned history off keeps nothing in it.
//! A shell that is not installed skips its test.

use super::test_pty::TestPty;
use super::*;
use std::time::{Duration, Instant};

fn find(candidates: &[&str]) -> Option<PathBuf> {
    candidates.iter().map(PathBuf::from).find(|path| path.is_file())
}

fn temp_base(name: &str) -> PathBuf {
    let base = std::env::temp_dir().join(format!(
        "cmux-tui-terminal-history-{name}-{}-{}",
        std::process::id(),
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos()
    ));
    fs::create_dir_all(&base).unwrap();
    fs::canonicalize(&base).unwrap()
}

/// Reads until `needle` appears after `from`; the offset past it.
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

/// One terminal's shell: `exe` integrated as `shell` with `env` (incognito
/// when asked), each of `inputs` typed at a prompt; the output after the first
/// prompt. The shell ends the way a closed pane ends it (SIGHUP on drop).
fn run(
    shell: Shell,
    exe: &Path,
    base: &Path,
    mut env: Vec<(String, String)>,
    incognito: bool,
    inputs: &[&[u8]],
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
    let mut command = cmux_pty::PtyCommand::new(&launched.command[0]);
    command.args(launched.command[1..].iter().cloned());
    command.env("TERM", "xterm-256color");
    for (key, value) in &launched.env {
        command.env(key.clone(), value.clone());
    }
    let size = cmux_pty::PtySize { rows: 24, cols: 120, pixel_width: 0, pixel_height: 0 };
    let mut pty = TestPty::spawn(size, command);
    let deadline = Instant::now() + Duration::from_secs(30);
    let mut output = Vec::new();
    let mut at = read_until(&mut pty, &mut output, 0, b"PROBE> ", deadline);
    let start = at;
    for input in inputs {
        pty.write(input);
        at = read_until(&mut pty, &mut output, at, b"PROBE> ", deadline);
    }
    pty.write(b"exit\n");
    while pty.spawned.child.try_wait().unwrap().is_none() {
        assert!(Instant::now() < deadline, "the shell did not exit");
        let _ = pty.recv_timeout(Duration::from_millis(50));
    }
    String::from_utf8_lossy(&output[start..]).into_owned()
}

struct Case {
    shell: Shell,
    exe: PathBuf,
    base: PathBuf,
    global: PathBuf,
    env: Vec<(String, String)>,
}

impl Case {
    fn with_terminal(&self, file: &str) -> Vec<(String, String)> {
        let mut env = self.env.clone();
        env.push((
            crate::terminal_history::HISTORY_FILE_ENV.to_string(),
            self.base.join(file).to_string_lossy().into_owned(),
        ));
        env
    }

    fn run(&self, file: &str, incognito: bool, inputs: &[&[u8]]) -> String {
        run(self.shell, &self.exe, &self.base, self.with_terminal(file), incognito, inputs)
    }
}

/// zsh with the user's history in a file (as macOS /etc/zshrc sets it).
fn zsh_case(name: &str, settings: &str) -> Option<Case> {
    let exe = find(&["/bin/zsh", "/usr/bin/zsh"])?;
    let base = temp_base(name);
    let user = base.join("user");
    fs::create_dir_all(&user).unwrap();
    let global = base.join("zsh_history");
    fs::write(&global, "echo OTHER_TERMINAL\n").unwrap();
    fs::write(user.join(".zshenv"), "unsetopt global_rcs\n").unwrap();
    fs::write(
        user.join(".zshrc"),
        format!("HISTFILE={}\nHISTSIZE=100\n{settings}\nPS1='PROBE> '\n", global.display()),
    )
    .unwrap();
    let env = vec![
        ("HOME".to_string(), base.to_string_lossy().into_owned()),
        ("ZDOTDIR".to_string(), user.to_string_lossy().into_owned()),
    ];
    Some(Case { shell: Shell::Zsh, exe, base, global, env })
}

/// bash with the user's history in a file.
fn bash_case(name: &str, settings: &str) -> Option<Case> {
    // Apple's /bin/bash gets no integration (see detect_shell).
    let exe = find(&["/opt/homebrew/bin/bash", "/usr/local/bin/bash", "/usr/bin/bash"])?;
    let base = temp_base(name);
    let global = base.join("bash_history");
    fs::write(&global, "echo OTHER_TERMINAL\n").unwrap();
    fs::write(
        base.join(".bashrc"),
        format!("HISTFILE={}\nHISTSIZE=100\n{settings}\nPS1='PROBE> '\n", global.display()),
    )
    .unwrap();
    let env = vec![("HOME".to_string(), base.to_string_lossy().into_owned())];
    Some(Case { shell: Shell::Bash, exe, base, global, env })
}

/// fish with its history in `XDG_DATA_HOME`.
fn fish_case(name: &str, settings: &str) -> Option<Case> {
    let exe = find(&["/opt/homebrew/bin/fish", "/usr/local/bin/fish", "/usr/bin/fish"])?;
    let base = temp_base(name);
    let config = base.join("config");
    let data = base.join("data");
    fs::create_dir_all(config.join("fish")).unwrap();
    fs::create_dir_all(data.join("fish")).unwrap();
    fs::create_dir_all(data.join("fish/generated_completions")).unwrap();
    let global = data.join("fish/fish_history");
    fs::write(
        config.join("fish/config.fish"),
        format!(
            "set -g fish_greeting\nset -g fish_autosuggestion_enabled 0\n{settings}\n\
             function fish_prompt\n    echo -n 'PROBE> '\nend\n"
        ),
    )
    .unwrap();
    let env = vec![
        ("HOME".to_string(), base.to_string_lossy().into_owned()),
        ("XDG_CONFIG_HOME".to_string(), config.to_string_lossy().into_owned()),
        ("XDG_DATA_HOME".to_string(), data.to_string_lossy().into_owned()),
    ];
    Some(Case { shell: Shell::Fish, exe, base, global, env })
}

/// fish 4.0 has `history append`, which the restore needs.
fn fish_appends(exe: &Path) -> bool {
    std::process::Command::new(exe)
        .arg("--version")
        .output()
        .ok()
        .and_then(|out| {
            let text = String::from_utf8_lossy(&out.stdout).into_owned();
            let version = text.rsplit(' ').next()?.trim().to_string();
            version.split('.').next()?.parse::<u32>().ok()
        })
        .is_some_and(|major| major >= 4)
}

const UP: &[u8] = b"\x1b[A\n";

/// Up in a restarted terminal recalls its own last command, not another
/// terminal's; a new terminal recalls global history; the global file gets
/// every command.
fn assert_own_history(case: &Case) {
    let fresh = case.run("fresh", false, &[UP]);
    assert!(fresh.contains("OTHER_TERMINAL"), "a new terminal recalls global history: {fresh:?}");
    case.run("a", false, &[b"echo ALPHA_$((6*7))\n"]);
    case.run("b", false, &[b"echo BRAVO_$((6*7))\n"]);
    let own = fs::read_to_string(case.base.join("a")).unwrap_or_default();
    assert_eq!(own, "echo ALPHA_$((6*7))\n", "the terminal's own file");
    let a = case.run("a", false, &[UP]);
    assert!(a.contains("ALPHA_42"), "Up recalls the terminal's own command: {a:?}");
    assert!(!a.contains("BRAVO_42"), "not another terminal's: {a:?}");
    let b = case.run("b", false, &[UP]);
    assert!(b.contains("BRAVO_42") && !b.contains("ALPHA_42"), "{b:?}");
    let global = fs::read_to_string(&case.global).unwrap_or_default();
    assert!(
        global.contains("echo ALPHA_$((6*7))") && global.contains("echo BRAVO_$((6*7))"),
        "the global history gets every command: {global:?}"
    );
    let _ = fs::remove_dir_all(&case.base);
}

/// An incognito terminal keeps nothing in its own file either.
fn assert_incognito_keeps_none(case: &Case) {
    case.run("private", true, &[b"echo SECRET_$((6*7))\n"]);
    assert!(!case.base.join("private").exists(), "an incognito terminal keeps no history");
    let _ = fs::remove_dir_all(&case.base);
}

/// The user's own choice to keep no history holds for the terminal's file.
fn assert_opt_out_keeps_none(case: &Case) {
    case.run("private", false, &[b"echo SECRET_$((6*7))\n"]);
    assert!(!case.base.join("private").exists(), "history off keeps no terminal history");
    let _ = fs::remove_dir_all(&case.base);
}

#[test]
fn a_zsh_terminal_recalls_its_own_history_after_a_restart() {
    let Some(case) = zsh_case("zsh", "SAVEHIST=100\nsetopt inc_append_history") else {
        eprintln!("skipped: zsh is not installed");
        return;
    };
    assert_own_history(&case);
}

#[test]
fn a_bash_terminal_recalls_its_own_history_after_a_restart() {
    let Some(case) = bash_case("bash", "PROMPT_COMMAND='history -a'") else {
        eprintln!("skipped: an integrated bash is not installed");
        return;
    };
    assert_own_history(&case);
}

#[test]
fn an_incognito_zsh_or_bash_terminal_keeps_no_own_history() {
    if let Some(case) = zsh_case("zsh-incognito", "SAVEHIST=100") {
        assert_incognito_keeps_none(&case);
    }
    if let Some(case) = bash_case("bash-incognito", "") {
        assert_incognito_keeps_none(&case);
    }
}

#[test]
fn a_user_who_keeps_no_history_gets_no_terminal_history() {
    for (name, settings) in
        [("zsh-nosave", "unset SAVEHIST"), ("zsh-devnull", "SAVEHIST=100\nHISTFILE=/dev/null")]
    {
        if let Some(case) = zsh_case(name, settings) {
            assert_opt_out_keeps_none(&case);
        }
    }
    for (name, settings) in
        [("bash-unset", "unset HISTFILE"), ("bash-devnull", "HISTFILE=/dev/null")]
    {
        if let Some(case) = bash_case(name, settings) {
            assert_opt_out_keeps_none(&case);
        }
    }
}

#[test]
fn a_fish_terminal_keeps_its_own_history() {
    let Some(case) = fish_case("fish", "") else {
        eprintln!("skipped: fish is not installed");
        return;
    };
    case.run("a", false, &[b"echo ALPHA_(math 6 '*' 7)\n"]);
    case.run("b", false, &[b"echo BRAVO_(math 6 '*' 7)\n"]);
    let own = fs::read_to_string(case.base.join("a")).unwrap_or_default();
    assert_eq!(own, "echo ALPHA_(math 6 '*' 7)\n", "the terminal's own file");
    if fish_appends(&case.exe) {
        let a = case.run("a", false, &[UP]);
        assert!(a.contains("ALPHA_42"), "Up recalls the terminal's own command: {a:?}");
        assert!(!a.contains("BRAVO_42"), "not another terminal's: {a:?}");
    }
    let global = fs::read_to_string(&case.global).unwrap_or_default();
    assert!(
        global.contains("ALPHA_") && global.contains("BRAVO_"),
        "fish's own history: {global:?}"
    );
    let _ = fs::remove_dir_all(&case.base);
}

#[test]
fn an_incognito_or_private_fish_keeps_no_own_history() {
    if let Some(case) = fish_case("fish-incognito", "") {
        case.run("private", true, &[b"echo SECRET\n"]);
        assert!(!case.base.join("private").exists(), "an incognito terminal keeps no history");
        let _ = fs::remove_dir_all(&case.base);
    }
    if let Some(case) = fish_case("fish-private", "set -g fish_private_mode 1") {
        case.run("private", false, &[b"echo SECRET\n"]);
        assert!(!case.base.join("private").exists(), "private mode keeps no terminal history");
        let _ = fs::remove_dir_all(&case.base);
    }
}

/// zsh: a command typed after one hist_ignore_space dropped, under the same
/// history number, is still recorded; the spaced one never is.
#[test]
fn a_zsh_records_the_command_after_a_spaced_one() {
    let Some(case) = zsh_case("zsh-space", "SAVEHIST=100\nsetopt hist_ignore_space") else {
        eprintln!("skipped: zsh is not installed");
        return;
    };
    case.run("a", false, &[b" echo HIDDEN\n", b"echo SHOWN\n"]);
    let own = fs::read_to_string(case.base.join("a")).unwrap_or_default();
    assert_eq!(own, "echo SHOWN\n");
    let _ = fs::remove_dir_all(&case.base);
}
