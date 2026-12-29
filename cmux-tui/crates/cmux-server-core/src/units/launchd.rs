//! launchd property lists (server.md 4.3; 9.3 `restart.notLoggedIn`).
//!
//! Output is the canonical form plutil writes (keys sorted, tab indent), so
//! the app agent plist equals the one scripts/cmux-next/bundle-server-helper.sh
//! stamps into the bundle byte for byte (tests/fixtures/app-service-agent.plist).
//!
//! The install mode is the argument `--mode <user|system>`, never a plist
//! `EnvironmentVariables` entry: launchd passes that environment to every
//! child of the job, including the user's shells.

use std::collections::BTreeMap;

use super::{UnitError, host_run_argv_with_mode};
use crate::layout::{LAUNCHD_LABEL, Layout, ServiceKind};
use crate::pg::valid_os_user;
use crate::platform::{InstallMode, Platform};

/// The bundled CLI, relative to the app bundle (SMAppService resolves
/// `BundleProgram` inside the bundle that registers the job).
pub const APP_BUNDLE_PROGRAM: &str = "Contents/Resources/bin/cmux";

enum Value {
    Str(String),
    Bool(bool),
    Int(u32),
    Array(Vec<Value>),
    Dict(BTreeMap<&'static str, Value>),
}

fn push_indent(out: &mut String, depth: usize) {
    const TABS: &str = "\t\t\t\t\t\t\t\t";
    let mut rem = depth;
    while rem >= TABS.len() {
        out.push_str(TABS);
        rem = rem.saturating_sub(TABS.len());
    }
    if let Some(slice) = TABS.get(..rem) {
        out.push_str(slice);
    }
}

fn push_xml_escaped(out: &mut String, value: &str) -> Result<(), UnitError> {
    if value.chars().any(|c| c.is_control()) {
        return Err(UnitError::UnsafePath("control character"));
    }
    let bytes = value.as_bytes();
    let mut start = 0usize;
    for (i, &b) in bytes.iter().enumerate() {
        let repl = match b {
            b'&' => "&amp;",
            b'<' => "&lt;",
            b'>' => "&gt;",
            b'"' => "&quot;",
            _ => continue,
        };
        if let Some(chunk) = value.get(start..i) {
            out.push_str(chunk);
        }
        out.push_str(repl);
        start = i.saturating_add(1);
    }
    if let Some(tail) = value.get(start..) {
        out.push_str(tail);
    }
    Ok(())
}

fn write(out: &mut String, value: &Value, depth: usize) -> Result<(), UnitError> {
    use std::fmt::Write as _;
    match value {
        Value::Str(s) => {
            push_indent(out, depth);
            out.push_str("<string>");
            push_xml_escaped(out, s)?;
            out.push_str("</string>\n");
        }
        Value::Bool(true) => {
            push_indent(out, depth);
            out.push_str("<true/>\n");
        }
        Value::Bool(false) => {
            push_indent(out, depth);
            out.push_str("<false/>\n");
        }
        Value::Int(n) => {
            push_indent(out, depth);
            let _ = writeln!(out, "<integer>{n}</integer>");
        }
        Value::Array(items) if items.is_empty() => {
            push_indent(out, depth);
            out.push_str("<array/>\n");
        }
        Value::Array(items) => {
            push_indent(out, depth);
            out.push_str("<array>\n");
            for item in items {
                write(out, item, depth.saturating_add(1))?;
            }
            push_indent(out, depth);
            out.push_str("</array>\n");
        }
        Value::Dict(entries) => {
            push_indent(out, depth);
            out.push_str("<dict>\n");
            let child_depth = depth.saturating_add(1);
            for (key, item) in entries {
                push_indent(out, child_depth);
                out.push_str("<key>");
                out.push_str(key);
                out.push_str("</key>\n");
                write(out, item, child_depth)?;
            }
            push_indent(out, depth);
            out.push_str("</dict>\n");
        }
    }
    Ok(())
}

fn document(root: BTreeMap<&'static str, Value>) -> Result<String, UnitError> {
    const HEADER: &str = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n\
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n\
<plist version=\"1.0\">\n";
    let mut out = String::with_capacity(1024);
    out.push_str(HEADER);
    write(&mut out, &Value::Dict(root), 0)?;
    out.push_str("</plist>\n");
    Ok(out)
}

fn program_arguments(program: &str, mode: InstallMode) -> Value {
    Value::Array(host_run_argv_with_mode(program, mode).into_iter().map(Value::Str).collect())
}

/// KeepAlive `{SuccessfulExit: false}`: restart only after a failure, so a
/// clean exit (the host was disabled) stays down.
///
/// Exit contract of `cmux host run` (every launchd job here relies on it):
/// exit status 0 ONLY on a deliberate stop (disable, unpair, uninstall, a
/// stop request). Every error path (bad arguments, a store or socket that
/// fails to open, a panic, a lost lock) exits non-zero, so launchd restarts
/// the job after ThrottleInterval. The `host run` parser lands with the
/// server stack and carries the test of this contract.
fn restart_on_failure() -> Value {
    Value::Dict(BTreeMap::from([("SuccessfulExit", Value::Bool(false))]))
}

/// The headless agent and the daemon: label `com.cmux.server`, the store
/// profile's binary, a log under `<state>/logs`.
fn headless_plist(layout: &Layout, user: Option<&str>) -> Result<String, UnitError> {
    let log = layout.logs().join("server.log").to_string();
    let mut root = BTreeMap::new();
    root.insert("Label", Value::Str(LAUNCHD_LABEL.to_owned()));
    root.insert("ProgramArguments", program_arguments(layout.current_cmux.as_str(), layout.mode));
    if let Some(user) = user {
        root.insert("UserName", Value::Str(user.to_owned()));
    }
    root.insert("RunAtLoad", Value::Bool(true));
    root.insert("KeepAlive", restart_on_failure());
    root.insert("ProcessType", Value::Str("Standard".to_owned()));
    root.insert("ThrottleInterval", Value::Int(10));
    root.insert("StandardOutPath", Value::Str(log.clone()));
    root.insert("StandardErrorPath", Value::Str(log));
    document(root)
}

/// `~/Library/LaunchAgents/com.cmux.server.plist` on a Mac without the app.
/// Runs only while the user is logged in. The app layout has a per-build
/// label: use [`app_service_agent_plist`].
pub fn launch_agent_plist(layout: &Layout) -> Result<String, UnitError> {
    if layout.platform != Platform::MacOs
        || layout.mode != InstallMode::User
        || !matches!(layout.service, ServiceKind::LaunchAgent { .. })
    {
        return Err(UnitError::WrongLayout);
    }
    headless_plist(layout, None)
}

/// `~/Library/LaunchAgents/com.cmux.server.plist` for the session service:
/// `<binary> daemon start --session <session>` (with the reap grace,
/// `session::SESSION_REAP_GRACE_SECONDS`), kept alive by launchd, with
/// its output in `<state>/logs/server.log`. Runs while the user is logged in.
pub fn session_launch_agent_plist(
    layout: &Layout,
    binary: &str,
    session: &str,
) -> Result<String, UnitError> {
    if layout.platform != Platform::MacOs
        || layout.mode != InstallMode::User
        || !matches!(layout.service, ServiceKind::LaunchAgent { .. })
    {
        return Err(UnitError::WrongLayout);
    }
    if !super::session::valid_session_name(session) {
        return Err(UnitError::BadSession);
    }
    if !binary.starts_with('/') {
        return Err(UnitError::UnsafePath("binary"));
    }
    let log = layout.logs().join("server.log").to_string();
    let argv = super::session::session_argv(binary, session);
    let mut root = BTreeMap::new();
    root.insert("Label", Value::Str(LAUNCHD_LABEL.to_owned()));
    root.insert("ProgramArguments", Value::Array(argv.into_iter().map(Value::Str).collect()));
    root.insert("RunAtLoad", Value::Bool(true));
    root.insert("KeepAlive", Value::Bool(true));
    root.insert("ProcessType", Value::Str("Standard".to_owned()));
    root.insert("ThrottleInterval", Value::Int(10));
    root.insert("StandardOutPath", Value::Str(log.clone()));
    root.insert("StandardErrorPath", Value::Str(log));
    document(root)
}

/// `/Library/LaunchDaemons/com.cmux.server.plist`: starts at boot without a
/// login and runs as `user` (the installing user for a user-mode layout, the
/// service user for a system-mode layout). Installed by the
/// `restart.notLoggedIn` fix with admin rights once.
pub fn launch_daemon_plist(layout: &Layout, user: &str) -> Result<String, UnitError> {
    if layout.platform != Platform::MacOs {
        return Err(UnitError::WrongLayout);
    }
    if !valid_os_user(user) {
        return Err(UnitError::BadUser);
    }
    headless_plist(layout, Some(user))
}

/// A plain reverse-DNS bundle id, the same rule as bundle-server-helper.sh:
/// `^[A-Za-z0-9][A-Za-z0-9.-]*[A-Za-z0-9]$`.
fn valid_bundle_id(id: &str) -> bool {
    let bytes = id.as_bytes();
    let edge = |b: &u8| b.is_ascii_alphanumeric();
    bytes.len() >= 2
        && bytes.first().is_some_and(edge)
        && bytes.last().is_some_and(edge)
        && bytes.iter().all(|b| b.is_ascii_alphanumeric() || *b == b'.' || *b == b'-')
}

/// The plist bundled in the app for `SMAppService.agent`
/// (`Contents/Library/LaunchAgents/com.cmux.server.plist`). The label is the
/// per-build `<bundle id>.server`, so every build has its own job. The plist
/// is sealed in a bundle that every user of the Mac shares: no environment,
/// no per-user path, no log path (`cmux host run` writes its own log).
/// KeepAlive `{SuccessfulExit: false}` restarts the job only after a failure,
/// at most once per ThrottleInterval (10 s).
pub fn app_service_agent_plist(layout: &Layout, bundle_id: &str) -> Result<String, UnitError> {
    if layout.platform != Platform::MacOs
        || layout.mode != InstallMode::User
        || !matches!(layout.service, ServiceKind::AppServiceAgent { .. })
    {
        return Err(UnitError::WrongLayout);
    }
    if !valid_bundle_id(bundle_id) {
        return Err(UnitError::BadBundleId);
    }
    let mut root = BTreeMap::new();
    root.insert("Label", Value::Str(format!("{bundle_id}.server")));
    root.insert("BundleProgram", Value::Str(APP_BUNDLE_PROGRAM.to_owned()));
    root.insert(
        "AssociatedBundleIdentifiers",
        Value::Array(vec![Value::Str(bundle_id.to_owned())]),
    );
    root.insert("ProgramArguments", program_arguments(APP_BUNDLE_PROGRAM, InstallMode::User));
    root.insert("RunAtLoad", Value::Bool(true));
    root.insert("KeepAlive", restart_on_failure());
    root.insert("ThrottleInterval", Value::Int(10));
    root.insert("ProcessType", Value::Str("Standard".to_owned()));
    document(root)
}
