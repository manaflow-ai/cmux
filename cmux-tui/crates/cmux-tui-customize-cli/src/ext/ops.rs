//! Daemon-backed `cmux ext` operations: reload, reload-config, capabilities, list, and remove.

use std::path::PathBuf;
use std::sync::mpsc::channel;

use serde_json::{Value, json};

use super::daemon;
use super::dev;
use super::{Field as _, Request, exit};
use crate::host::{GlobalArgs, OutputMode};

/// The app id `ext reload NAME` asks for: `NAME` is `local/NAME`, and an
/// id with its publisher (`local/x`, `acme/x` from `CMUX_APPS_DIRS`) is
/// itself. `None` for a word that names no app.
pub(crate) fn reload_target(name: &str) -> Option<String> {
    let ok = |part: &str| {
        !part.is_empty()
            && part.chars().all(|c| c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '.'))
    };
    match name.split_once('/') {
        Some((publisher, app)) if ok(publisher) && ok(app) => Some(name.to_string()),
        None if ok(name) => Some(format!("local/{name}")),
        _ => None,
    }
}

/// `ext reload [NAME]`: one `apps-reload`, then a line per app. Exit 1 when
/// a script did not load (the last good view stays), 3 with no daemon.
pub(crate) fn reload(global: &GlobalArgs, app: Option<&str>, json_out: bool) -> i32 {
    match reload_call(global, app) {
        Ok(data) => {
            if json_out {
                println!("{data}");
            } else {
                print!("{}", reload_text(&data));
            }
            reload_exit(&data)
        }
        Err((code, message)) => {
            eprintln!("cmux: {message}");
            code
        }
    }
}

/// How long a `customize` verb waits for the daemon to load the folder it
/// rewrote. Past it the verb returns anyway: the daemon's watch still loads it.
const CUSTOMIZE_LOAD_DEADLINE: std::time::Duration = std::time::Duration::from_secs(10);

/// How the daemon took a customization folder a `customize` verb rewrote.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum FolderLoad {
    /// It read the folder: the views in it are what cmux shows now.
    Loaded,
    /// It refused the folder, with why (its views stay as they were).
    Refused(String),
    /// No daemon runs, it is in safe mode, it is older than
    /// `apps-reload-local` or it did not answer in time: its watch loads the
    /// folder when it can, as before.
    NotAsked,
}

/// Asks the daemon to load the customization folder now and waits for its
/// answer (`apps-reload-local`, the pass its folder watch runs): a
/// `customize use` returns with the look's views (its New Tab page, its
/// sidebar section) loaded, instead of seconds before the watch's late event
/// on a loaded Mac, when a New Tab page opened at once found no app to show
/// and showed cmux's own page for its whole life. Best effort: the verb
/// is a file change and works with no daemon.
pub fn load_customize_folder(global: &GlobalArgs, folder: &std::path::Path) -> FolderLoad {
    let (sender, wakes) = channel();
    let Ok(mut daemon) = daemon::Daemon::connect(global, sender, wakes) else {
        return FolderLoad::NotAsked;
    };
    let folder = folder.display().to_string();
    let Ok(asked) = daemon.send(json!({ "cmd": "apps-reload-local", "folders": [&folder] })) else {
        return FolderLoad::NotAsked;
    };
    let answer = daemon.wait(
        std::time::Instant::now()
            .checked_add(CUSTOMIZE_LOAD_DEADLINE)
            .unwrap_or_else(std::time::Instant::now),
        |value| {
            (value.get("id").and_then(Value::as_str) == Some(asked.as_str()))
                .then(|| daemon::answer(value))
        },
    );
    // An older daemon refuses the request it cannot parse: its watch loads the folder.
    let Ok(Ok(data)) = answer else { return FolderLoad::NotAsked };
    if data.field("safeMode").as_bool() == Some(true) {
        return FolderLoad::NotAsked;
    }
    let refused = data.field("rejected").as_array().into_iter().flatten().find_map(|rejected| {
        (rejected.field("dir").as_str() == Some(folder.as_str()))
            .then(|| rejected.field("issue").as_str().unwrap_or("refused").to_owned())
    });
    refused.map_or(FolderLoad::Loaded, FolderLoad::Refused)
}

/// One daemon request on the session socket `global` names: the answer's data, or the daemon's
/// refusal as `code: message`; `Err` when there is no daemon or it did not answer.
pub fn daemon_call(global: &GlobalArgs, request: Value) -> Result<Result<Value, String>, String> {
    let (sender, wakes) = channel();
    let mut daemon = daemon::Daemon::connect(global, sender, wakes)?;
    daemon.call(request).map_err(|_| "the cmux daemon did not answer".to_string())
}

/// The daemon's `apps-reload` answer, or an exit code and message.
pub(crate) fn reload_call(global: &GlobalArgs, app: Option<&str>) -> Result<Value, (i32, String)> {
    let (sender, wakes) = channel();
    let mut daemon = daemon::Daemon::connect(global, sender, wakes)
        .map_err(|message| (exit::NO_DAEMON, message))?;
    let mut request = json!({ "cmd": "apps-reload" });
    if let Some(app) = app
        && let Some(obj) = request.as_object_mut()
    {
        obj.insert("app".to_owned(), json!(app));
    }
    let older = || {
        (
            1,
            format!(
                "the running daemon cannot reload extensions on request (it is older than cmux ext reload); restart it with this cmux: {}",
                crate::host::restart_routed_daemon()
            ),
        )
    };
    let data = match daemon.call(request) {
        Ok(Ok(data)) => data,
        // A daemon from before `apps-reload` refuses the request it cannot parse.
        Ok(Err(message)) if message.contains("unknown variant `apps-reload`") => {
            return Err(older());
        }
        Ok(Err(message)) => return Err((1, message)),
        Err(_) => return Err((exit::NO_DAEMON, "the cmux daemon did not answer".to_string())),
    };
    if data.field("reloaded").as_array().is_none() {
        return Err(older());
    }
    Ok(data)
}

/// 0 when every asked script loaded, else 1.
pub(crate) fn reload_exit(data: &Value) -> i32 {
    if data.field("refused").as_array().is_some_and(|refused| !refused.is_empty()) {
        exit::LOAD_FAILED
    } else {
        exit::OK
    }
}

/// `reloaded local/x`, `local/y did not load (the last good version stays): REASON`,
/// `removed local/z`; `no extensions in a local folder` when there was none.
pub(crate) fn reload_text(data: &Value) -> String {
    let list =
        |key: &str| -> Vec<Value> { data.field(key).as_array().cloned().unwrap_or_default() };
    let mut out = String::new();
    for app in list("reloaded") {
        out.push_str(&format!("reloaded {}\n", app.as_str().unwrap_or("?")));
    }
    for row in list("refused") {
        let reason = row.field("reason").as_str().unwrap_or("");
        let reason = reason.strip_prefix("init: ").unwrap_or(reason);
        out.push_str(&format!(
            "{} did not load (the last good version stays):\n  {reason}\n",
            row.field("app").as_str().unwrap_or("?")
        ));
    }
    for app in list("removed") {
        out.push_str(&format!("removed {} (its folder is gone)\n", app.as_str().unwrap_or("?")));
    }
    if out.is_empty() {
        out.push_str("no extensions in a local folder (cmux ext new NAME makes one)\n");
    }
    out
}

/// `cmux [global options] reload-config [--json]`: one reload
/// for cmux. The app reads `cmux-next.json` and the Ghostty config again
/// (its Reload Configuration action), and the daemon reruns every local
/// extension (`apps-reload`). Either half runs when the other cannot: with
/// no app, the extensions still reload; the exit names the worse half.
pub fn run_reload_config_if_requested(args: &[String]) -> Option<i32> {
    let (mut global, words) = crate::host::parse_globals(args).ok()?;
    let (verb, rest) = words.split_first()?;
    if verb != "reload-config" {
        return None;
    }
    let mut extra = Vec::new();
    for word in rest {
        match word.as_str() {
            "--json" => global.output = OutputMode::Json,
            "-h" | "--help" => {
                println!(
                    "usage: cmux reload-config [--json]\n\n  Reads cmux-next.json and the Ghostty config again, and reruns every extension in a\n  local folder (cmux ext reload). A file that does not parse, or a script that does not\n  load, keeps the last good version and is named with its file and line."
                );
                return Some(exit::OK);
            }
            other => extra.push(other.to_string()),
        }
    }
    if !extra.is_empty() {
        eprintln!("cmux: reload-config takes no arguments (got {})", extra.join(" "));
        return Some(exit::USAGE);
    }
    let json_out = matches!(global.output, OutputMode::Json | OutputMode::JsonLines);
    let settings = reload_settings(&global);
    let extensions = reload_call(&global, None);
    let code = match (&settings, &extensions) {
        (_, Ok(data)) if reload_exit(data) != exit::OK => exit::LOAD_FAILED,
        (Err(_), Err((code, _))) => *code,
        (Err(_), Ok(_)) | (Ok(()), Err(_)) => 1,
        (Ok(()), Ok(_)) => exit::OK,
    };
    if json_out {
        let half = |ok: bool, error: Option<String>| match error {
            None if ok => json!({ "ok": true }),
            error => json!({ "ok": false, "error": error }),
        };
        println!(
            "{}",
            json!({
                "settings": half(settings.is_ok(), settings.as_ref().err().cloned()),
                "extensions": match &extensions {
                    Ok(data) => data.clone(),
                    Err((_, message)) => json!({ "ok": false, "error": message }),
                },
            })
        );
    } else {
        match &settings {
            Ok(()) => println!("reloaded cmux-next.json and the Ghostty config"),
            Err(message) => eprintln!("cmux: settings not reloaded: {message}"),
        }
        match &extensions {
            Ok(data) => print!("{}", reload_text(data)),
            Err((_, message)) => eprintln!("cmux: extensions not reloaded: {message}"),
        }
    }
    Some(code)
}

/// The app's `reloadConfiguration` action (Reload Configuration in the
/// palette and the app menu): settings and the Ghostty config.
fn reload_settings(global: &GlobalArgs) -> Result<(), String> {
    crate::host::reload_app_configuration(global)
}

/// `ext capabilities`: the running daemon's capability manifest
/// (`apps-capabilities`), so the answer is the API that cmux serves.
pub(crate) fn capabilities(global: &GlobalArgs, op: Option<&str>, json_out: bool) -> i32 {
    let (sender, wakes) = channel();
    let mut daemon = match daemon::Daemon::connect(global, sender, wakes) {
        Ok(daemon) => daemon,
        Err(message) => {
            eprintln!("cmux: {message}");
            return exit::NO_DAEMON;
        }
    };
    let request = match op {
        Some(op) => json!({ "cmd": "apps-capabilities", "op": op }),
        None => json!({ "cmd": "apps-capabilities" }),
    };
    let data = match daemon.call(request) {
        Ok(Ok(data)) => data,
        Ok(Err(message)) => {
            eprintln!("cmux: {message}");
            return 1;
        }
        Err(_) => {
            eprintln!("cmux: the cmux daemon did not answer");
            return exit::NO_DAEMON;
        }
    };
    if data.field("ops").as_array().is_none() {
        eprintln!(
            "cmux: the running daemon has no capability manifest (it is older than cmux ext capabilities); restart it with this cmux: {}",
            crate::host::restart_routed_daemon()
        );
        return 1;
    }
    if json_out {
        println!("{data}");
    } else {
        print!("{}", capabilities_table(&data));
    }
    exit::OK
}

/// The text form: one line per op (op, scope, class, risk, gesture or
/// escalation), then the never list's size and the API version.
pub(crate) fn capabilities_table(data: &Value) -> String {
    let rows: Vec<[String; 4]> = data
        .field("ops")
        .as_array()
        .into_iter()
        .flatten()
        .map(|row| {
            let text = |key: &str| row.field(key).as_str().unwrap_or("-").to_string();
            if row.field("never").as_bool() == Some(true) {
                return [text("op"), "never".into(), "-".into(), text("consent")];
            }
            let mut notes = Vec::new();
            if row.field("gesture").as_bool() == Some(true) {
                notes.push("needs a user gesture".to_string());
            }
            if let Some(scope) = row.field("escalation").field("scope").as_str() {
                notes.push(format!("with a command: {scope}"));
            }
            if row.field("external").as_bool() == Some(true) {
                notes.push("refused when sandboxed".to_string());
            }
            let risk = row.field("risk").as_str().unwrap_or("no grant");
            [text("op"), text("scope"), format!("{} {risk}", text("class")), notes.join("; ")]
        })
        .collect();
    const HEADERS: [&str; 4] = ["OP", "SCOPE", "CLASS RISK", "NOTES"];
    let mut widths = HEADERS.map(str::len);
    for row in &rows {
        for (width, cell) in widths.iter_mut().zip(row) {
            *width = (*width).max(cell.chars().count());
        }
    }
    let mut out = String::new();
    let mut line = |cells: [&str; 4]| {
        let text = format!(
            "{:w0$}  {:w1$}  {:w2$}  {}",
            cells[0],
            cells[1],
            cells[2],
            cells[3],
            w0 = widths[0],
            w1 = widths[1],
            w2 = widths[2]
        );
        out.push_str(text.trim_end());
        out.push('\n');
    };
    line(HEADERS);
    for row in &rows {
        line([&row[0], &row[1], &row[2], &row[3]]);
    }
    if let Some(never) = data.field("never").as_array() {
        out.push_str(&format!(
            "{} ops no app may call (cmux ext capabilities --op NAME says why one is refused)\n",
            never.len()
        ));
    }
    if let Some(version) = data.field("apiVersion").as_str() {
        out.push_str(&format!("cmux app API {version}\n"));
    }
    out.push_str(
        "Each surface's reference, with a working example: cmux customize docs [SURFACE]; \
copy-paste prompts for common goals: cmux customize prompts\n",
    );
    out
}

/// `ext list` (the `local/` apps the daemon loads) and `ext remove ID` (drops
/// the folder `ext dev` made for it; the daemon's reload removes the app).
pub(crate) fn list_or_remove(global: &GlobalArgs, request: Request, json_out: bool) -> i32 {
    let (sender, wakes) = channel();
    let mut daemon = match daemon::Daemon::connect(global, sender, wakes) {
        Ok(daemon) => daemon,
        Err(message) => {
            eprintln!("cmux: {message}");
            return exit::NO_DAEMON;
        }
    };
    let data = match daemon.call(json!({ "cmd": "apps-list" })) {
        Ok(Ok(data)) => data,
        Ok(Err(message)) => {
            eprintln!("cmux: {message}");
            return 1;
        }
        Err(_) => {
            eprintln!("cmux: the cmux daemon did not answer");
            return exit::NO_DAEMON;
        }
    };
    match request {
        Request::Remove { app } => {
            let Some(local_dir) = data.field("local_dir").as_str() else {
                eprintln!(
                    "cmux: the running daemon does not say where it loads local apps from; restart it with this cmux: {}",
                    crate::host::restart_routed_daemon()
                );
                return 1;
            };
            // `parse` checked the id: `local/` once, then a plain folder name.
            let name = app.strip_prefix("local/").unwrap_or(&app);
            let folder = PathBuf::from(local_dir).join(name);
            match dev::remove_made_folder(&folder) {
                Ok(true) => {
                    println!("removed {app} (its copy in {} is deleted)", folder.display());
                    exit::OK
                }
                Ok(false) => {
                    eprintln!(
                        "cmux: `cmux ext dev` did not load {app}; other apps: `cmux apps remove {app}`"
                    );
                    1
                }
                Err(message) => {
                    eprintln!("cmux: {message}");
                    1
                }
            }
        }
        _ => {
            let rows = dev::list_rows(&data);
            if json_out {
                println!("{}", json!({ "extensions": rows }));
            } else if rows.is_empty() {
                println!("no local extensions (cmux ext new NAME makes one)");
            } else {
                print!("{}", dev::list_table(&rows));
            }
            exit::OK
        }
    }
}
