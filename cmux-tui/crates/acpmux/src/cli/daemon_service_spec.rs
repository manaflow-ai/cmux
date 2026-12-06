//! LaunchAgent / systemd unit / Windows task identifiers and plist helpers shared between
//! daemon lifecycle management, remote host setup, and `acpmux-cli`'s `daemon service`.

use crate::cli::hosts;
use std::path::{Path, PathBuf};

/// The launchd label and systemd unit `host setup` uses too.
pub const LAUNCHD_LABEL: &str = "com.acpmux.daemon";
pub const SYSTEMD_SERVICE: &str = "acpmux.service";
/// The Windows logon task's name in Task Scheduler's root folder.
pub const TASK_NAME: &str = "acpmux";
/// Where the fallback logon entry goes when Task Scheduler refuses the task: this user's Run key,
/// value [`TASK_NAME`].
pub const RUN_KEY: &str = r"HKCU\Software\Microsoft\Windows\CurrentVersion\Run";

/// What an app-held LaunchAgent runs under `/bin/sh -c`: the app's acpmux (`$0`) while it is
/// there, else `~/.local/bin/acpmux` (`$1`), so a deleted app never leaves launchd retrying a
/// missing binary.
pub const FALLBACK_SCRIPT: &str =
    r#"[ -x "$0" ] && exec "$0" daemon run; exec "$1" daemon run"#;

pub fn plist_path(home: &Path) -> PathBuf {
    home.join("Library/LaunchAgents").join(format!("{LAUNCHD_LABEL}.plist"))
}

/// The user unit's path under `home`.
pub fn unit_path(home: &Path) -> PathBuf {
    home.join(".config/systemd/user").join(SYSTEMD_SERVICE)
}

/// `host setup`'s plist for `home` (XML-escaped: a home is data, not markup).
pub fn plist_text(home: &Path) -> String {
    let home = home.display().to_string();
    let home = home.replace('&', "&amp;").replace('<', "&lt;").replace('>', "&gt;");
    hosts::PLIST.replace("__HOME__", &home)
}

/// The acpmux `home`'s LaunchAgent runs when it is not an app's: `~/.local/bin/acpmux`.
pub fn local_bin(home: &Path) -> PathBuf {
    home.join(".local/bin/acpmux")
}

/// The `bin` folder of the cmux app whose bundled binary `exe` is (`X.app/Contents/Resources/bin/`),
/// when that app may run this user's LaunchAgent.
pub fn app_bin_dir(exe: &Path) -> Option<&Path> {
    let dir = exe.parent()?;
    let resources = dir.parent()?;
    let contents = resources.parent()?;
    let app = contents.parent()?;
    let named = |p: &Path, n: &str| p.file_name().is_some_and(|f| f == n);
    let is_app = app.extension().is_some_and(|e| e == "app")
        && named(contents, "Contents")
        && named(resources, "Resources")
        && named(dir, "bin");
    let stem = app.file_stem().map(|s| s.to_string_lossy().into_owned()).unwrap_or_default();
    let dev = stem == "cmux DEV" || stem.starts_with("cmux DEV ");
    let unstable = crate::daemon::exe_path::classify(exe, &std::env::temp_dir()).is_some()
        || exe.components().any(|c| c.as_os_str() == "AppTranslocation");
    (is_app && !dev && !unstable).then_some(dir)
}

/// The strings of a plist's `ProgramArguments` array, XML-unescaped.
fn plist_arguments(text: &str) -> Option<Vec<String>> {
    let (_, rest) = text.split_once("<key>ProgramArguments</key>")?;
    let (_, rest) = rest.split_once("<array>")?;
    let (array, _) = rest.split_once("</array>")?;
    let unescape = |s: &str| s.replace("&lt;", "<").replace("&gt;", ">").replace("&amp;", "&");
    Some(
        array
            .split("<string>")
            .skip(1)
            .filter_map(|s| s.split_once("</string>").map(|(v, _)| unescape(v)))
            .collect(),
    )
}

/// The acpmux a `com.acpmux.daemon` plist's text runs: its program, or, for the
/// [`FALLBACK_SCRIPT`] form, the app's acpmux it tries first.
pub fn plist_program(text: &str) -> Option<PathBuf> {
    let args = plist_arguments(text)?;
    let first = args.first()?;
    if first == "/bin/sh" && args.get(2).map(String::as_str) == Some(FALLBACK_SCRIPT) {
        return args.get(3).map(PathBuf::from);
    }
    Some(PathBuf::from(first))
}

/// The program launchd reports for the job that runs `program` (`launchctl print`'s
/// `program`): the fallback shell for an app's acpmux.
pub fn launchd_argv0(home: &Path, program: &Path) -> PathBuf {
    if program == local_bin(home) { program.to_path_buf() } else { PathBuf::from("/bin/sh") }
}

/// Which acpmux this user's LaunchAgent runs.
pub fn launchd_program(
    home: &Path,
    exe: &Path,
    existing: Option<&str>,
    exists: &dyn Fn(&Path) -> bool,
) -> PathBuf {
    if let Some(dir) = app_bin_dir(exe) {
        return dir.join("acpmux");
    }
    existing
        .and_then(plist_program)
        .filter(|program| {
            program.file_name().is_some_and(|n| n == "acpmux")
                && app_bin_dir(program).is_some()
                && exists(program)
        })
        .unwrap_or_else(|| local_bin(home))
}

/// The program of a loaded job, from `launchctl print gui/<uid>/<label>` (`program = PATH`).
pub fn loaded_program(printed: &str) -> Option<PathBuf> {
    printed.lines().find_map(|line| {
        let value = line.trim().strip_prefix("program")?.trim_start().strip_prefix('=')?;
        Some(PathBuf::from(value.trim()))
    })
}

/// The LaunchAgent for `home` that runs `program`.
pub fn plist_for(home: &Path, program: &Path) -> String {
    let text = plist_text(home);
    if program == local_bin(home) {
        return text;
    }
    let escape = |p: &Path| {
        p.display().to_string().replace('&', "&amp;").replace('<', "&lt;").replace('>', "&gt;")
    };
    let home_text = escape(home);
    let cli = program.with_file_name("cmux");
    let extra = format!(
        "<key>ACPMUX_LOCAL_ROUTER</key><string>1</string><key>ACPMUX_SECRET_TOOLS</key><string>1</string><key>CMUX_BUNDLED_CLI_PATH</key><string>{}</string>",
        escape(&cli)
    );
    let script = FALLBACK_SCRIPT.replace('&', "&amp;").replace('<', "&lt;").replace('>', "&gt;");
    text.replacen(
        &format!(
            "<array><string>{home_text}/.local/bin/acpmux</string><string>daemon</string><string>run</string></array>"
        ),
        &format!(
            "<array><string>/bin/sh</string><string>-c</string><string>{script}</string><string>{}</string><string>{home_text}/.local/bin/acpmux</string></array>",
            escape(program)
        ),
        1,
    )
    .replacen(
        &format!("<key>HOME</key><string>{home_text}</string></dict>"),
        &format!("<key>HOME</key><string>{home_text}</string>{extra}</dict>"),
        1,
    )
}

/// The logon task's XML record under `home` (the OS account home, as the plist's).
pub fn task_path(home: &Path) -> PathBuf {
    crate::config::default_home_in(home).join("logon-task.xml")
}
