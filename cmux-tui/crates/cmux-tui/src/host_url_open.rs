//! The web opener of an SSH host's terminals (Remote Spaces scenario S10).
//!
//! A daemon that `cmux-tui remote-link` starts on a host (it sets
//! [`MARKER_ENV`] on the mux owner) gives its panes a `BROWSER` of its own
//! when its environment has none: a launcher in this build's folder
//! (`builds/<key>/bin/cmux-open-url`) that runs this build's [`MODE`]. `gh
//! auth login`, `xdg-open` on a host with no desktop, a test runner's report:
//! each asks the host daemon (`url-open`, commands.md "Guest browser
//! opening") for the terminal in `CMUX_TUI_TERMINAL_ID`. The daemon hands the
//! request to the person's app, which may open it, hold it for a click, or
//! refuse it. The request names no computer: the app uses the sender's.
//!
//! Nothing opens on the host. An answer of false prints the address on
//! stderr, so the person can still copy it, and exits 0 (a program such as
//! `gh` then goes on). Only one http or https URL per argument is taken; any
//! other argument is refused with exit 2, and no `open` or `xdg-open` is
//! replaced. A `BROWSER` the person set (in the daemon's environment or in
//! their shell startup files, which run after this) wins. The URL is never
//! put in a log.

use std::io::{BufRead as _, BufReader, Write as _};
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::time::Duration;

use serde_json::{Value, json};

/// The private argv mode the launcher runs.
pub(crate) const MODE: &str = "__host-open-url";

/// Set by `remote-link` on the daemon it starts on a host.
pub(crate) const MARKER_ENV: &str = "CMUX_TUI_HOST_BROWSER";

/// The launcher's file name, as a terminal's `BROWSER` names it.
const OPENER_NAME: &str = "cmux-open-url";

/// The daemon waits five seconds for the app; this is the client's fence.
const WAIT: Duration = Duration::from_secs(8);

/// The longest URL the daemon takes (`url_open::validate_url`).
const MAX_URL: usize = 16_384;

/// Adds `BROWSER` naming this build's launcher to a host daemon's panes:
/// only for a daemon `remote-link` started, never over a `BROWSER` its
/// environment has, and never beside the app's bundled CLI (its own opener).
pub(crate) fn configure_pane(
    options: &mut cmux_tui_core::SurfaceOptions,
    executable: &Path,
    build: Option<PathBuf>,
) {
    let set = |key: &str| std::env::var_os(key).is_some_and(|value| !value.is_empty());
    if std::env::var_os(MARKER_ENV).is_none_or(|value| value != "1")
        || set("BROWSER")
        || set("CMUX_BUNDLED_CLI_PATH")
    {
        return;
    }
    let Some(launcher) = build.and_then(|build| write_launcher(&build, executable)) else {
        return;
    };
    // gh splits `BROWSER` on spaces: a path with one would run something else.
    match launcher.into_os_string().into_string() {
        Ok(path) if !path.contains(char::is_whitespace) => {
            options.extra_env.push(("BROWSER".into(), path));
        }
        _ => {}
    }
}

/// Writes (when its content changed) and returns the launcher in `build`.
fn write_launcher(build: &Path, executable: &Path) -> Option<PathBuf> {
    let launcher = build.join("bin").join(OPENER_NAME);
    let script = format!(
        "#!/bin/sh\nexec {} {MODE} \"$@\"\n",
        crate::agent_hook_install::shell_quote(executable.to_str()?),
    );
    let current = crate::agent_hook_install::is_executable_file(&launcher)
        && std::fs::read(&launcher).is_ok_and(|existing| existing == script.as_bytes());
    if !current {
        std::fs::create_dir_all(launcher.parent()?).ok()?;
        crate::agent_hook_install::replace_rewritable_file(
            &launcher,
            script.as_bytes(),
            Some(0o755),
        )
        .ok()?;
    }
    Some(launcher)
}

/// The launcher's mode: asks the daemon to open each URL argument.
pub(crate) fn run(args: &[String]) -> i32 {
    let urls: Vec<&String> = args.iter().filter(|arg| arg.as_str() != "--").collect();
    if urls.is_empty() {
        eprintln!("{OPENER_NAME}: give an http or https address to open");
        return 2;
    }
    // Every argument first: a refused one opens nothing.
    if let Some(position) = urls.iter().position(|url| !is_web_url(url)) {
        eprintln!(
            "{OPENER_NAME}: argument {} is not an http or https address; nothing was opened",
            position + 1
        );
        return 2;
    }
    let terminal = std::env::var("CMUX_TUI_TERMINAL_ID").ok().filter(|id| !id.is_empty());
    let socket = std::env::var_os("CMUX_TUI_SOCKET").filter(|path| !path.is_empty());
    for url in urls {
        let opened = match (&terminal, &socket) {
            (Some(terminal), Some(socket)) => ask(Path::new(socket), terminal, url),
            _ => false,
        };
        if !opened {
            eprintln!("Open this address in a browser: {url}");
        }
    }
    0
}

/// One `url-open` request; true only when the daemon says the app opened it.
fn ask(socket: &Path, terminal: &str, url: &str) -> bool {
    let Ok(stream) = UnixStream::connect(socket) else { return false };
    if stream.set_read_timeout(Some(WAIT)).is_err() || stream.set_write_timeout(Some(WAIT)).is_err()
    {
        return false;
    }
    let request = json!({"id": 1, "cmd": "url-open", "terminal_id": terminal, "url": url});
    let Ok(mut writer) = stream.try_clone() else { return false };
    if writeln!(writer, "{request}").is_err() {
        return false;
    }
    let mut line = String::new();
    if BufReader::new(stream).read_line(&mut line).is_err() {
        return false;
    }
    serde_json::from_str::<Value>(&line)
        .ok()
        .and_then(|reply| reply.get("data")?.get("opened")?.as_bool())
        .unwrap_or(false)
}

/// An absolute http or https URL with a host, no whitespace or control
/// character, at most [`MAX_URL`] bytes: what `url-open` takes.
fn is_web_url(text: &str) -> bool {
    if text.len() > MAX_URL || text.chars().any(|c| c.is_whitespace() || c.is_control()) {
        return false;
    }
    let lower = text.to_ascii_lowercase();
    let Some(rest) = lower.strip_prefix("https://").or_else(|| lower.strip_prefix("http://"))
    else {
        return false;
    };
    let authority = rest.split(['/', '?', '#']).next().unwrap_or_default();
    let host = authority.rsplit('@').next().unwrap_or_default();
    !host.is_empty() && !host.starts_with(':')
}
