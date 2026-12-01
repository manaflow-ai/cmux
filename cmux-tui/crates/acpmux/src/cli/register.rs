//! `acpmux register`: the CLI side of giving a Claude Code chat acpmux did not start a name
//! (`hub/register.rs`), written so the command teaches itself.
//!
//! Leo, 2026-12-01, after fleet sessions got "no session matches" for his desktop chat and
//! concluded it could not be messaged at all: "tbh maybe we ought to make the ergo wrt the
//! registering better? onboarding and teaching for those commands". The command existed; what
//! was missing was every place that says so:
//!
//! - `acpmux register` with no name says what this shell is and gives the command to run.
//! - `acpmux register NAME` from the chat's own shell is one step (the daemon's `one_step`),
//!   and its answer says how others reach the chat and what keeps the name across a restart.
//! - `acpmux register --list` shows the registered chats and whether each answers.
//! - `acpmux register --install-hook` adds the renew hook to Claude Code's settings, only when
//!   a person at a terminal says yes.

use anyhow::{Result, bail};
use serde_json::{Value, json};
use std::io::{BufRead as _, IsTerminal as _, Write as _};
use std::path::{Path, PathBuf};

/// `acpmux register --help`, whole: the one step first, then what keeps the name.
pub(crate) const LONG_ABOUT: &str = "Give a Claude Code session acpmux did not start (the Claude desktop app's Code tab, a terminal `claude`) a stable name, so `acpmux send NAME` from any machine that peers this one reaches it (queued and tried again while it is not running, `send --status`) and its own `acpmux send` goes out under NAME.\n\nOne step: the session runs `acpmux register NAME` in its own shell (ask the chat: \"run acpmux register NAME\"). It is registered at once and told so in its inbox. With no NAME it says what this shell is and proposes one.\n\nTwo steps, when anything but the chat itself runs it (a script the chat started): a one-time code goes into the session's inbox, saying who asked, and the session agrees with `acpmux register NAME --code CODE`.\n\nA registration is good for one Claude Code process (a new process has a new token): `acpmux register --install-hook`, run once by the person, adds `acpmux register --renew` to Claude Code's SessionStart and Stop hooks, and the name then survives every restart that resumes the conversation. `acpmux register --list` shows the registered chats, whether each answers, and what ends it.\n\nmacOS only (the daemon checks the process is Claude Code by its signature). A Codex desktop thread does not register (nothing ties a shell to its thread): start Codex with `acpmux new -m codex -n NAME`. A brand-new session registers after its first turn, once it has a transcript. A chat's first `acpmux send` starts this itself, as claude-desktop-<first 8 of its session id>";

/// The examples under `acpmux register --help`.
pub(crate) const EXAMPLES: &str = "Examples:\n  # In the desktop chat's own shell (its Bash tool): what is this shell, and which name?\n  acpmux register\n  # Register it: one step\n  acpmux register desktop-zoe\n  # From any machine\n  acpmux send --no-wait build-mac/desktop-zoe 'Merged #812'\n  # Keep the name across restarts: once, by the person, in a terminal\n  acpmux register --install-hook\n  # Which chats are registered here, and do they answer?\n  acpmux register --list\n  # Only when a script ran the first command: the chat agrees with the code it was sent\n  acpmux register NAME --code CODE";

/// `acpmux register`'s arguments (`cli/command.rs` `Command::Register`).
#[derive(Debug, clap::Args)]
pub struct RegisterArgs {
    /// The name, e.g. desktop-zoe. Without it (and without a flag): what this shell is, and
    /// the command to run.
    pub name: Option<String>,
    /// The one-time code acpmux delivered into this session's inbox when something other
    /// than the chat itself asked: the second step, run by the session that received it.
    #[arg(long, conflicts_with_all = ["renew", "list", "install_hook"], requires = "name")]
    pub code: Option<String>,
    /// For a Claude Code hook (SessionStart, Stop): hand a registered chat's new token to
    /// acpmux after Claude Code restarted with `--resume`, so its name reaches it again with
    /// no one running `register`. Silent, never fails, and delivers nothing to a chat that
    /// never registered. `--install-hook` adds it.
    #[arg(long, conflicts_with_all = ["list", "install_hook"])]
    pub renew: bool,
    /// The chats registered on this machine: whether each answers now, and what ends its
    /// registration.
    #[arg(long, conflicts_with_all = ["name", "install_hook"])]
    pub list: bool,
    /// Add `acpmux register --renew` to Claude Code's SessionStart and Stop hooks (its
    /// settings.json), so registered chats keep their names across restarts. Shows the
    /// change and asks before writing; outside a terminal it only prints the lines.
    #[arg(long, conflicts_with = "name")]
    pub install_hook: bool,
    /// Whether the chat is reached with this process (registered, or through the bridge):
    /// an answer only. No code is ever delivered for it: only `acpmux send` from the chat's
    /// own shell, or `acpmux register NAME`, sends one. Starts no daemon, never fails.
    #[arg(long, hide = true, conflicts_with_all = ["code", "renew", "list", "install_hook"], requires = "name")]
    pub auto: bool,
}

/// What the shell `acpmux register` runs in is.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Shell {
    /// A session acpmux started: it has a name already.
    Acpmux,
    /// A Claude Code chat acpmux did not start, with its inbox: it registers, as `proposed`
    /// when it picks no name (the name its first `acpmux send` would take).
    Claude { proposed: String },
    /// Claude Code, but with no inbox or session id in the environment (an old Claude Code, or
    /// a process that dropped them).
    ClaudeNoInbox,
    /// Anything else: a person's terminal, Codex, another harness.
    Other,
}

/// The [`Shell`] `env` describes.
pub(crate) fn shell_of(env: impl Fn(&str) -> Option<String>) -> Shell {
    let set = |key: &str| env(key).is_some_and(|v| !v.trim().is_empty());
    if crate::cli::sender::in_session(&env) {
        return Shell::Acpmux;
    }
    if !set("CLAUDECODE") {
        return Shell::Other;
    }
    // `ACPMUX_FROM` names a sender for a send; it does not change which chat this shell is.
    let chat = |key: &str| if key == crate::cli::sender::FROM_ENV { None } else { env(key) };
    match crate::cli::reply_address::auto_register_in(chat, false) {
        Some(want) => Shell::Claude { proposed: want.name },
        None => Shell::ClaudeNoInbox,
    }
}

/// What `acpmux register` with no name prints: what `shell` is and the one command to run.
/// `mac` is whether this is macOS, the only place a chat registers.
pub(crate) fn explain_text(program: &str, host: &str, shell: &Shell, mac: bool) -> String {
    let about = format!(
        "`{program} register NAME` gives a Claude Code chat {program} did not start (the Claude desktop app's Code tab, a terminal `claude`) a name other sessions and machines message: `{program} send {host}/NAME MESSAGE`."
    );
    let rest = format!(
        "Registered chats and whether they answer: `{program} register --list`. Keeping a name across restarts: `{program} register --install-hook`. All of it: `{program} register --help`."
    );
    let here = match shell {
        _ if !mac => format!(
            "Nothing registered: a chat registers only on macOS, where the daemon proves a process is Claude Code by its signature. Here, start the session with `{program} new -n NAME` instead."
        ),
        Shell::Acpmux => format!(
            "Nothing to register: {program} started this session, so it has a name already (`{program} ls` shows it)."
        ),
        Shell::Claude { proposed } => format!(
            "Nothing registered yet. This shell is a Claude Code chat with no {program} name. To register it, run:\n  {program} register {proposed}\nor pick the name yourself (`{program} register desktop-zoe`). One step: no code to copy."
        ),
        Shell::ClaudeNoInbox => format!(
            "Nothing registered: this is a Claude Code shell without its inbox (CLAUDE_CODE_MESSAGING_SOCKET, CLAUDE_CODE_MESSAGING_TOKEN, CLAUDE_CODE_SESSION_ID), which {program} delivers through. Run `{program} register NAME` from the chat's own Bash tool, in a Claude Code new enough to export them."
        ),
        Shell::Other => format!(
            "Nothing registered: this shell is not inside a Claude Code chat, and a chat is registered only from its own shell. In the chat, ask it: \"run `{program} register NAME`\". A Codex session gets its name at start: `{program} new -m codex -n NAME`."
        ),
    };
    format!("{about}\n{here}\n{rest}")
}

/// `acpmux register`, every form.
pub(crate) async fn dispatch(args: RegisterArgs, json_out: bool) -> Result<()> {
    let print = |v: &Value| {
        if json_out {
            crate::cli::output::print_json(v);
        }
    };
    match args {
        // cmux's hook's step: bounded, and never a failure the session sees.
        RegisterArgs { auto: true, name: Some(name), .. } => {
            print(&crate::cli::reply_address::auto(name).await);
            Ok(())
        }
        // A hook's step: bounded, silent, and never a failure the session sees.
        RegisterArgs { renew: true, .. } => {
            print(&crate::cli::reply_address::renew().await);
            Ok(())
        }
        RegisterArgs { list: true, .. } => list(json_out).await,
        RegisterArgs { install_hook: true, .. } => install_hook(json_out),
        RegisterArgs { name: None, .. } => explain(json_out),
        RegisterArgs { name: Some(name), code, .. } => run(name, code, json_out).await,
    }
}

/// `acpmux register` with no name and no flag.
pub(crate) fn explain(json_out: bool) -> Result<()> {
    let shell = shell_of(|key| std::env::var(key).ok());
    let mac = cfg!(target_os = "macos");
    let program = crate::cli::entry::program();
    let host = crate::host_pressure::host_name();
    if json_out {
        let (kind, proposed) = match &shell {
            Shell::Acpmux => ("acpmux_session", None),
            Shell::Claude { proposed } => ("claude_code", Some(proposed.clone())),
            Shell::ClaudeNoInbox => ("claude_code_no_inbox", None),
            Shell::Other => ("other", None),
        };
        let command = proposed.as_ref().filter(|_| mac).map(|n| format!("{program} register {n}"));
        crate::cli::output::print_json(&json!({
            "registered": false, "shell": kind, "proposed": proposed, "command": command,
            "host": host, "supported": mac,
        }));
    } else {
        println!("{}", explain_text(program, &host, &shell, mac));
    }
    Ok(())
}

/// The lines `acpmux register NAME` prints for the daemon's answer `v`: the code is on its way
/// (`pending`), or the chat is registered, with how others reach it and what keeps the name.
/// `hook` is whether the renew hook is in Claude Code's settings.
pub(crate) fn answer_text(program: &str, host: &str, name: &str, v: &Value, hook: bool) -> String {
    let flag = |k: &str| v.get(k).and_then(Value::as_bool);
    if flag("pending") == Some(true) {
        return format!(
            "not registered yet: this did not come straight from the chat's own shell, so a one-time code went into the chat's inbox (a message from acpmux that says who asked). The chat agrees by running the `{program} register {name} --code ...` line it gives, within ten minutes."
        );
    }
    let field = |k: &str| v.get(k).and_then(Value::as_str).unwrap_or_default();
    let name = Some(field("name")).filter(|n| !n.is_empty()).unwrap_or(name);
    let how = match field("token") {
        "registered" => "delivered with its own messaging token",
        _ => "reached over ACP",
    };
    let mut out = format!(
        "registered {name} ({} session {}): {how}\nothers reach it with: {program} send {host}/{name} MESSAGE",
        field("family"),
        field("agentSessionId")
    );
    match flag("delivered") {
        Some(true) => out.push_str("\na first message from acpmux reached this chat: delivery works"),
        Some(false) => out.push_str(&format!(
            "\nbut a first message did not reach this chat ({}): `{program} register --list` says whether it answers",
            field("deliveryError")
        )),
        None => {}
    }
    if field("token") == "registered" {
        out.push_str(&if hook {
            "\nthe renew hook is installed: the name survives restarts that resume this conversation".to_owned()
        } else {
            format!(
                "\nthe name lasts until this Claude Code process exits. To keep it across restarts, the person runs once, in a terminal: {program} register --install-hook"
            )
        });
    }
    out
}

/// `acpmux register NAME [--code CODE]`.
pub(crate) async fn run(name: String, code: Option<String>, json_out: bool) -> Result<()> {
    let client = crate::daemon::connect(true).await?;
    let env = |k: &str| std::env::var(k).ok().filter(|v| !v.is_empty());
    // Claude Code exports both to its Bash commands and hooks (its documented inbox).
    let socket = env("CLAUDE_CODE_MESSAGING_SOCKET");
    let token = socket.as_ref().and(env("CLAUDE_CODE_MESSAGING_TOKEN"));
    // `direct`: finish in one step when the daemon sees the chat itself ran this
    // (`hub/register.rs` `one_step`); an older daemon ignores it and sends the code.
    let params = json!({
        "name": name, "socket": socket, "token": token, "code": code,
        "direct": code.is_none(),
    });
    let v = client.request(crate::rpc::method::MUX_REGISTER, params).await?;
    if json_out {
        crate::cli::output::print_json(&v);
    } else {
        let hook = hook_installed(&settings_path());
        let host = crate::host_pressure::host_name();
        println!("{}", answer_text(crate::cli::entry::program(), &host, &name, &v, hook));
    }
    Ok(())
}

/// What `acpmux register --list` prints for the daemon's `v` (`hub/register_list.rs`).
pub(crate) fn list_text(program: &str, v: &Value, hook: bool, settings: &Path) -> String {
    let host = v.get("host").and_then(Value::as_str).unwrap_or("this machine");
    let rows: Vec<&Value> =
        v.get("registered").and_then(Value::as_array).into_iter().flatten().collect();
    let mut out = if rows.is_empty() {
        format!(
            "no chat is registered on {host}. In a Claude desktop or terminal chat's own shell: `{program} register NAME` (`{program} register` there proposes one)"
        )
    } else {
        let width = rows.iter().filter_map(|r| r["name"].as_str()).map(str::len).max().unwrap_or(0);
        let mut out = format!("registered chats on {host}: send to {host}/NAME");
        for r in rows {
            let name = r["name"].as_str().unwrap_or_default();
            let state = match (r["answers"].as_bool(), r["pid"].as_u64(), r["why"].as_str()) {
                (Some(true), Some(pid), _) => format!("answers (process {pid})"),
                (Some(true), None, _) => "answers".to_owned(),
                (_, _, Some(why)) => format!("does not answer: {why}"),
                _ => "does not answer".to_owned(),
            };
            out.push_str(&format!("\n  {name:width$}  {state}"));
        }
        out
    };
    out.push_str(&if hook {
        format!(
            "\nrenew hook: installed in {}; a name survives restarts that resume its conversation",
            settings.display()
        )
    } else {
        format!(
            "\nrenew hook: not in {}; each name ends when its Claude Code process exits. `{program} register --install-hook` keeps them across restarts",
            settings.display()
        )
    });
    out
}

/// `acpmux register --list`.
pub(crate) async fn list(json_out: bool) -> Result<()> {
    let client = crate::daemon::connect(true).await?;
    let program = crate::cli::entry::program();
    let answer = client.request(crate::rpc::method::MUX_REGISTER, json!({"list": true})).await;
    let mut v = match answer {
        Ok(v) => v,
        // A daemon from before `--list` reads the request as a register with no name.
        Err(e) if e.to_string().contains("name is required") => bail!(
            "this machine's {program} daemon is older than `register --list`; `{program} ls` shows a registered chat's row, with why it is unreachable under STUCK"
        ),
        Err(e) => return Err(e),
    };
    let settings = settings_path();
    let hook = hook_installed(&settings);
    if json_out {
        if let Some(o) = v.as_object_mut() {
            o.insert("renewHook".into(), json!({"installed": hook, "settings": settings}));
        }
        crate::cli::output::print_json(&v);
    } else {
        println!("{}", list_text(program, &v, hook, &settings));
    }
    Ok(())
}

/// Claude Code's user settings file: `CLAUDE_CONFIG_DIR`, else `~/.claude`.
pub(crate) fn settings_path() -> PathBuf {
    std::env::var_os("CLAUDE_CONFIG_DIR")
        .filter(|v| !v.is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| dirs::home_dir().unwrap_or_default().join(".claude"))
        .join("settings.json")
}

/// The hook events the renewal runs at: a session's start (every source), and each turn's end,
/// which reaches a daemon that was down at the start.
const HOOK_EVENTS: [&str; 2] = ["SessionStart", "Stop"];

/// What marks a hook command as the renewal: this CLI's flag, or a wrapper script named for it.
const HOOK_MARKS: [&str; 2] = ["register --renew", "acpmux_renew_hook"];

/// Whether `doc` (a Claude Code settings document) runs the renewal at `event`.
fn event_has_hook(doc: &Value, event: &str) -> bool {
    doc.get("hooks")
        .and_then(|h| h.get(event))
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(|group| group.get("hooks").and_then(Value::as_array))
        .flatten()
        .filter_map(|hook| hook.get("command").and_then(Value::as_str))
        .any(|command| HOOK_MARKS.iter().any(|mark| command.contains(mark)))
}

/// Whether the settings file at `path` runs the renewal at a session's start.
pub(crate) fn hook_installed(path: &Path) -> bool {
    std::fs::read(path)
        .ok()
        .and_then(|b| serde_json::from_slice::<Value>(&b).ok())
        .is_some_and(|doc| event_has_hook(&doc, "SessionStart"))
}

/// `doc` with the renewal `command` added to each of [`HOOK_EVENTS`] that lacks it, and the
/// events it was added to: none when it is installed already. Everything else in `doc` is
/// kept. A document whose `hooks` is not what Claude Code writes is refused, never rewritten.
pub(crate) fn with_hook(doc: &Value, command: &str) -> Result<(Value, Vec<&'static str>), String> {
    let mut out = if doc.is_null() { json!({}) } else { doc.clone() };
    let root = out.as_object_mut().ok_or("the settings file is not a JSON object")?;
    let hooks = root.entry("hooks").or_insert_with(|| json!({}));
    let hooks = hooks.as_object_mut().ok_or("its `hooks` is not an object")?;
    let mut added = Vec::new();
    for event in HOOK_EVENTS {
        if event_has_hook(doc, event) {
            continue;
        }
        let groups = hooks.entry(event).or_insert_with(|| json!([]));
        let groups =
            groups.as_array_mut().ok_or_else(|| format!("its `hooks.{event}` is not a list"))?;
        groups.push(json!({"hooks": [{"type": "command", "command": command}]}));
        added.push(event);
    }
    Ok((out, added))
}

/// `word` as one shell word.
fn shell_word(word: &str) -> String {
    let plain = !word.is_empty()
        && word.chars().all(|c| c.is_ascii_alphanumeric() || "/._-+:@%".contains(c));
    if plain { word.to_owned() } else { format!("'{}'", word.replace('\'', "'\\''")) }
}

/// The hook's command: `program` (`acpmux`, or `cmux agent`) by the full path its first word
/// has on `path` (PATH), since a hook the desktop app runs does not get a login shell's PATH.
/// The path is kept as PATH gives it, so a link that follows updates keeps working.
pub(crate) fn hook_command(program: &str, path: Option<&std::ffi::OsStr>) -> String {
    let mut words = program.split_whitespace();
    let first = words.next().unwrap_or("acpmux");
    let found = path
        .into_iter()
        .flat_map(|dirs| std::env::split_paths(dirs))
        .map(|dir| dir.join(first))
        .find(|p| p.is_absolute() && p.is_file());
    let first = found.map_or_else(|| first.to_owned(), |p| p.display().to_string());
    let mut out = shell_word(&first);
    for word in words.chain(["register", "--renew"]) {
        out.push(' ');
        out.push_str(word);
    }
    out
}

/// `acpmux register --install-hook`: shows the renewal hook and where it goes, and writes it
/// only when a person at a terminal answers yes. An agent's shell (no terminal) gets the lines
/// and writes nothing: Claude Code's settings are the person's to change.
pub(crate) fn install_hook(json_out: bool) -> Result<()> {
    let program = crate::cli::entry::program();
    let path = settings_path();
    let command = hook_command(program, std::env::var_os("PATH").as_deref());
    let doc = match std::fs::read(&path) {
        Ok(bytes) => serde_json::from_slice::<Value>(&bytes).map_err(|e| {
            anyhow::anyhow!(
                "{} is not JSON ({e}): nothing written. Add a `{command}` command hook under hooks.SessionStart and hooks.Stop by hand",
                path.display()
            )
        })?,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Value::Null,
        Err(e) => bail!("could not read {}: {e}", path.display()),
    };
    let (next, added) = with_hook(&doc, &command).map_err(|why| {
        anyhow::anyhow!(
            "{}: {why}: nothing written. Add a `{command}` command hook under hooks.SessionStart and hooks.Stop by hand",
            path.display()
        )
    })?;
    let group = json!({"hooks": [{"type": "command", "command": command}]});
    if json_out {
        crate::cli::output::print_json(&json!({
            "settings": path, "command": command, "installed": added.is_empty(),
            "missing": added, "group": group, "written": false,
        }));
        return Ok(());
    }
    if added.is_empty() {
        println!(
            "the renew hook is already in {}: registered chats keep their names across restarts that resume their conversation",
            path.display()
        );
        return Ok(());
    }
    println!(
        "The renew hook hands a restarted Claude Code session's new messaging token to {program}, so a registered chat keeps its name. It is silent, takes at most 3 s, never fails a session, and does nothing in a chat that never registered.\n\nIt goes in {} under hooks.{}, as this entry:\n  {group}\n",
        path.display(),
        added.join(" and hooks.")
    );
    if !(std::io::stdin().is_terminal() && std::io::stdout().is_terminal()) {
        println!(
            "Nothing written: this is not a terminal. A person runs `{program} register --install-hook` in a terminal and answers y, or adds the entry by hand."
        );
        return Ok(());
    }
    print!("Add it to {}? [y/N] ", path.display());
    std::io::stdout().flush()?;
    let mut answer = String::new();
    std::io::stdin().lock().read_line(&mut answer)?;
    if !matches!(answer.trim().to_ascii_lowercase().as_str(), "y" | "yes") {
        println!("Nothing written.");
        return Ok(());
    }
    if path.exists() {
        let backup = path.with_extension("json.before-acpmux-renew-hook");
        std::fs::copy(&path, &backup)?;
        println!("kept the file as it was at {}", backup.display());
    } else if let Some(dir) = path.parent() {
        std::fs::create_dir_all(dir)?;
    }
    let mut bytes = serde_json::to_vec_pretty(&next)?;
    bytes.push(b'\n');
    crate::config::write_atomic(&path, &bytes)?;
    println!(
        "added. Every Claude Code session started from now on renews its registration, so a registered chat keeps its name through its next restart (`{program} register --list`)."
    );
    Ok(())
}

#[cfg(all(test, acpmux_tests_cli))]
#[path = "register_tests.rs"]
mod tests;
