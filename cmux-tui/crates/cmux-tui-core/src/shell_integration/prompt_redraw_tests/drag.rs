//! A window drag across a command line the person has typed but not run
//! (cmux bench: a fresh zsh + powerlevel10k pane ended a drag with rows of
//! prompt pieces). Each test starts the real shell with the daemon's
//! integration in a PTY, types a line, then drags the PTY and the daemon's
//! terminal narrow (12 columns) and wide (70) and back, step by step, letting
//! the shell answer each size as a pane in a drag does. Back at the first
//! size the screen must read as it did before the drag: the prompt once, the
//! typed text once and whole, no prompt pieces left above it.
//!
//! Each shell runs it at its first prompt and after its first command, with a
//! short line and one that wraps: a fresh pane's first prompt is marked
//! differently (zsh's integration cannot put its prompt mark in a PS1 that a
//! theme sets in a later precmd hook, as powerlevel10k does), and the clear
//! must leave a wrapped command line to the shell's redraw.

use super::*;

/// A greeting wider than the first size, so the drag reflows it too.
const GREETING: &str = "Last login: Wed Dec  2 06:36:25 on ttys007 from 10.0.0.1";

/// Typed command lines, never run. No spaces: the check joins the rows with
/// their trailing blanks removed, and a space at a row's end would go.
const SHORT: &str = ":typed-short-line";
const LONG: &str = ":typed-long-line-0123456789abcdefghij0123456789abcdefghij0123456789";

/// The sizes of the drag: from 40 columns down to 12, up to 70, back to 40;
/// rows follow the width as in a corner drag.
fn drag_sizes() -> Vec<(u16, u16)> {
    let mut cols: Vec<u16> = (12..40).rev().step_by(4).collect();
    cols.extend((12..=70).step_by(6));
    cols.extend((40..70).rev().step_by(6));
    cols.push(40);
    cols.into_iter().map(|c| (c, 6 + c / 4)).collect()
}

/// The screen and its scrollback as one string: every row with its
/// trailing blanks removed, joined, so a soft-wrapped line reads whole at
/// any width.
fn joined(term: &mut ghostty_vt::Terminal) -> String {
    term.plain_text().unwrap().lines().map(str::trim_end).collect()
}

/// One shell set up for the drags: its launch, its HOME (removed after),
/// the working directory, and a piece of its prompt that arrives with it.
struct Setup {
    name: &'static str,
    launched: ShellLaunch,
    base: PathBuf,
    cwd: PathBuf,
    ready: &'static [u8],
}

/// A shell on a PTY with the daemon's terminal behind it.
struct Pane {
    pty: TestPty,
    term: ghostty_vt::Terminal,
    size: (u16, u16),
    ready: &'static [u8],
}

impl Pane {
    fn start(setup: &Setup) -> Self {
        let size = (40, 16);
        let mut command = cmux_pty::PtyCommand::new(&setup.launched.command[0]);
        command.args(setup.launched.command[1..].iter().cloned());
        command.env("TERM", "xterm-256color");
        command.cwd(&setup.cwd);
        for (key, value) in &setup.launched.env {
            command.env(key.clone(), value.clone());
        }
        let pty = TestPty::spawn(pty_size(size), command);
        // The daemon's scrollback: a drag's narrow rows push the rows above
        // the prompt into it, and the check reads them there.
        let term = ghostty_vt::Terminal::new(
            size.0,
            size.1,
            crate::surface::DEFAULT_SCROLLBACK_LIMIT_BYTES,
            ghostty_vt::Callbacks::default(),
        )
        .unwrap();
        let mut pane = Self { pty, term, size, ready: setup.ready };
        pane.read(Some(setup.ready));
        pane
    }

    /// Parses the shell's output until `needle` (if any) came and the shell
    /// then wrote nothing for a while: its answer is whole.
    fn read(&mut self, needle: Option<&[u8]>) {
        let output = read_until_quiet(&mut self.pty, needle, Duration::from_millis(150));
        self.term.vt_write(&output);
    }

    fn type_text(&mut self, text: &str) {
        self.pty.write(text.as_bytes());
        self.read(Some(&text.as_bytes()[text.len() - 8..]));
    }

    /// Resizes the PTY and the terminal together, as the daemon does, and
    /// takes the shell's redraw for the new size: its first chunk (a shell
    /// at a prompt answers every SIGWINCH), then the rest until it is quiet.
    fn resize(&mut self, size: (u16, u16)) {
        self.size = size;
        self.pty.spawned.master.resize(pty_size(size)).unwrap();
        self.term.resize(size.0, size.1, 8, 16).unwrap();
        if let Ok(first) = self.pty.recv_timeout(Duration::from_secs(2)) {
            self.term.vt_write(&first);
            self.read(None);
        }
    }

    /// Types `text`, drags, and compares the screen with the one before the
    /// drag; then erases the line. The error describes the difference.
    fn drag_with_typed(&mut self, what: &str, text: &str) -> Result<(), String> {
        self.type_text(text);
        let before = joined(&mut self.term);
        if before.matches(text).count() != 1 {
            return Err(format!(
                "{what}: typed {text}, but the screen does not show it once:\n{before}"
            ));
        }
        for size in drag_sizes() {
            self.resize(size);
        }
        let after = joined(&mut self.term);
        // ^U erases the line in zsh, bash and fish.
        self.pty.write(b"\x15");
        self.read(None);
        if after == before {
            return Ok(());
        }
        Err(format!(
            "{what}: a drag back to {}x{} changed the screen\nbefore:\n{before}\nafter:\n{after}\nrows:\n{}",
            self.size.0,
            self.size.1,
            self.term.plain_text().unwrap()
        ))
    }

    fn run(&mut self, command: &str) {
        self.pty.write(format!("{command}\r").as_bytes());
        self.read(Some(self.ready));
    }
}

fn pty_size((cols, rows): (u16, u16)) -> cmux_pty::PtySize {
    cmux_pty::PtySize { rows, cols, pixel_width: 0, pixel_height: 0 }
}

/// The four drags of one shell: a short and a wrapping line, at the first
/// prompt and after a first command. Each failed drag's description.
fn drag_failures(setup: &Setup, pane: &mut Pane) -> Vec<String> {
    let name = setup.name;
    let mut failures = Vec::new();
    for (when, text) in [("first prompt", SHORT), ("first prompt", LONG)] {
        failures.extend(pane.drag_with_typed(&format!("{name}, {when}"), text).err());
    }
    pane.run("true");
    for (when, text) in [("after a command", SHORT), ("after a command", LONG)] {
        failures.extend(pane.drag_with_typed(&format!("{name}, {when}"), text).err());
    }
    failures
}

fn drags(setup: Setup) {
    let mut pane = Pane::start(&setup);
    let failures = drag_failures(&setup, &mut pane);
    pane.pty.write_quietly(b"exit\r");
    drop(pane);
    let _ = fs::remove_dir_all(&setup.base);
    assert!(failures.is_empty(), "{}", failures.join("\n\n"));
}

/// HOME with the startup files for each shell and a working directory.
fn home(name: &str) -> (PathBuf, PathBuf) {
    let base = temp_base(&format!("drag-{name}"));
    let cwd = base.join("projects/drag-test/tools");
    fs::create_dir_all(&cwd).unwrap();
    fs::write(base.join(".zshenv"), "unsetopt global_rcs\n").unwrap();
    (base, cwd)
}

fn env(base: &Path) -> Vec<(String, String)> {
    vec![
        ("HOME".to_string(), base.to_string_lossy().into_owned()),
        ("ZDOTDIR".to_string(), base.to_string_lossy().into_owned()),
        ("XDG_CONFIG_HOME".to_string(), base.join("config").to_string_lossy().into_owned()),
        ("LANG".to_string(), "C.UTF-8".into()),
        ("LC_ALL".to_string(), "C.UTF-8".into()),
    ]
}

fn zsh_setup() -> Option<Setup> {
    let Some(zsh) = shell_path(Shell::Zsh) else {
        test_pty::skip("PROMPT-REDRAW-SKIP", "zsh", "zsh is not installed");
        return None;
    };
    let (base, cwd) = home("zsh");
    fs::write(
        base.join(".zshrc"),
        format!("print -r -- '{GREETING}'\nPS1='%~ zsh-left> '\nRPS1='zsh-right'\n"),
    )
    .unwrap();
    let launched = launch(Shell::Zsh, &zsh, &base, env(&base));
    Some(Setup { name: "zsh", launched, base, cwd, ready: b"zsh-left> " })
}

/// A theme that sets the prompt from a precmd hook it keeps last, as
/// powerlevel10k does: zsh's integration cannot mark that PS1.
fn zsh_theme_setup() -> Option<Setup> {
    let Some(zsh) = shell_path(Shell::Zsh) else {
        test_pty::skip("PROMPT-REDRAW-SKIP", "zsh", "zsh is not installed");
        return None;
    };
    let (base, cwd) = home("zsh-theme");
    fs::write(
        base.join(".zshrc"),
        format!(
            r#"print -r -- '{GREETING}'
_drag_theme_precmd() {{
  PS1='%~ theme-left> '
  RPS1='theme-right'
  precmd_functions=(${{precmd_functions:#_drag_theme_precmd}} _drag_theme_precmd)
}}
precmd_functions+=(_drag_theme_precmd)
"#
        ),
    )
    .unwrap();
    let launched = launch(Shell::Zsh, &zsh, &base, env(&base));
    Some(Setup { name: "zsh theme", launched, base, cwd, ready: b"theme-left> " })
}

fn zsh_powerlevel10k_setup() -> Option<Setup> {
    let Some(zsh) = shell_path(Shell::Zsh) else {
        test_pty::skip("PROMPT-REDRAW-SKIP", "zsh", "zsh is not installed");
        return None;
    };
    let Some(p10k) = test_pty::powerlevel10k() else {
        test_pty::skip("PROMPT-REDRAW-SKIP", "powerlevel10k", "could not fetch it");
        return None;
    };
    let (base, cwd) = home("zsh-p10k");
    // The classic style with the bench's segments: the directory on the
    // left, status and conda on the right. Nothing that forks a daemon or
    // reads the network (gitstatus), and no instant prompt cache.
    fs::write(
        base.join(".zshrc"),
        format!(
            r#"print -r -- '{GREETING}'
source '{p10k}/config/p10k-classic.zsh'
typeset -g POWERLEVEL9K_DISABLE_GITSTATUS=true
typeset -g POWERLEVEL9K_INSTANT_PROMPT=off
typeset -g POWERLEVEL9K_LEFT_PROMPT_ELEMENTS=(dir)
typeset -g POWERLEVEL9K_RIGHT_PROMPT_ELEMENTS=(status anaconda)
typeset -g POWERLEVEL9K_STATUS_OK=true
source '{p10k}/powerlevel10k.zsh-theme'
"#,
            p10k = p10k.display()
        ),
    )
    .unwrap();
    let mut env = env(&base);
    env.push(("CONDA_PREFIX".into(), "/opt/conda".into()));
    env.push(("CONDA_DEFAULT_ENV".into(), "base".into()));
    let launched = launch(Shell::Zsh, &zsh, &base, env);
    Some(Setup { name: "zsh + powerlevel10k", launched, base, cwd, ready: b"tools" })
}

fn bash_setup() -> Option<Setup> {
    // Apple's /bin/bash 3.2 gets no integration (see detect_shell); macOS
    // takes the pinned bash 5.3.
    let Some(bash) = shell_path(Shell::Bash) else {
        test_pty::skip("PROMPT-REDRAW-SKIP", "bash", "an integrated bash is not installed");
        return None;
    };
    let (base, cwd) = home("bash");
    fs::write(base.join(".bashrc"), format!("echo '{GREETING}'\nPS1='\\w bash-left> '\n")).unwrap();
    let launched = launch(Shell::Bash, &bash, &base, env(&base));
    Some(Setup { name: "bash", launched, base, cwd, ready: b"bash-left> " })
}

/// Bash with a two-line PS1. readline repaints only the line after the
/// prompt's last newline, so the clear must leave the first line alone.
fn bash_two_line_setup() -> Option<Setup> {
    let Some(bash) = shell_path(Shell::Bash) else {
        test_pty::skip("PROMPT-REDRAW-SKIP", "bash", "an integrated bash is not installed");
        return None;
    };
    let (base, cwd) = home("bash-two-line");
    fs::write(
        base.join(".bashrc"),
        format!("echo '{GREETING}'\nPS1='\\w bash-top\\nbash-left> '\n"),
    )
    .unwrap();
    let launched = launch(Shell::Bash, &bash, &base, env(&base));
    Some(Setup { name: "bash two-line prompt", launched, base, cwd, ready: b"bash-left> " })
}

fn fish_setup() -> Option<Setup> {
    let Some(fish) = shell_path(Shell::Fish) else {
        test_pty::skip("PROMPT-REDRAW-SKIP", "fish", "fish is not installed");
        return None;
    };
    let (base, cwd) = home("fish");
    let config = base.join("config/fish");
    fs::create_dir_all(&config).unwrap();
    fs::write(
        config.join("config.fish"),
        format!(
            "set -g fish_greeting '{GREETING}'\nfunction fish_prompt\n    echo -n (prompt_pwd)' fish-left> '\nend\nfunction fish_right_prompt\n    echo -n fish-right\nend\n"
        ),
    )
    .unwrap();
    let launched = launch(Shell::Fish, &fish, &base, env(&base));
    Some(Setup { name: "fish", launched, base, cwd, ready: b"fish-left> " })
}

#[test]
fn prompt_redraw_zsh_keeps_one_prompt_and_typed_text_through_a_drag() {
    if let Some(setup) = zsh_setup() {
        drags(setup);
    }
}

#[test]
fn prompt_redraw_zsh_theme_prompt_keeps_one_prompt_and_typed_text_through_a_drag() {
    if let Some(setup) = zsh_theme_setup() {
        drags(setup);
    }
}

#[test]
fn prompt_redraw_zsh_powerlevel10k_keeps_one_prompt_and_typed_text_through_a_drag() {
    if let Some(setup) = zsh_powerlevel10k_setup() {
        drags(setup);
    }
}

#[test]
fn prompt_redraw_bash_keeps_one_prompt_and_typed_text_through_a_drag() {
    if let Some(setup) = bash_setup() {
        drags(setup);
    }
}

#[test]
fn prompt_redraw_bash_two_line_prompt_keeps_one_prompt_and_typed_text_through_a_drag() {
    if let Some(setup) = bash_two_line_setup() {
        drags(setup);
    }
}

#[test]
fn prompt_redraw_fish_keeps_one_prompt_and_typed_text_through_a_drag() {
    if let Some(setup) = fish_setup() {
        drags(setup);
    }
}
