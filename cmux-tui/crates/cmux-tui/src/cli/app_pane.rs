//! `cmux app-pane list [--json]`: the windows of this Mac an app pane can show (Leo, 2026-12-14: "im
//! just saying we could try embedding apps"), front to back, by the rule the app and the screen host
//! use (cmux-rd-proto `app_pane::offered`). `cmux app-pane open (--app NAME | --window ID) [--device D]`
//! is the app action `appPane.open`: the app resolves the name (`app_pane::resolve`) and opens the pane.

use cmux_rd_proto::app_pane::{self, OfferedWindow};
use serde_json::{Value, json};

use super::super::parse_globals;
use super::OutputMode;

const USAGE: &str = "usage: cmux app-pane list [--json]\n       cmux app-pane open (--app NAME | --window ID) [--device DEVICE]\n\n  list: the windows of this Mac an app pane can show, front to back: id, app, size and title.\n  open: shows one window live in a new pane tab and takes its keyboard and mouse, without moving your\n        pointer or changing the front app. --app takes an app's name or bundle id (its frontmost window),\n        or a window title; --window takes an id from `list`. Without --device it is this Mac's window;\n        --device names another of your Macs (Screen Sharing), with --window (its More › Show App Window lists them).";

/// What the user asked for.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) enum Request {
    List,
    Help,
}

/// Parses the words after `app-pane`; `None` for a verb the app runs (`open`).
pub(super) fn parse(args: &[String]) -> Option<Result<Request, String>> {
    let (verb, rest) = args.split_first()?;
    match verb.as_str() {
        "list" => match rest {
            [] => Some(Ok(Request::List)),
            [flag] if matches!(flag.as_str(), "-h" | "--help") => Some(Ok(Request::Help)),
            _ => Some(Err(USAGE.to_string())),
        },
        "-h" | "--help" | "help" if rest.is_empty() => Some(Ok(Request::Help)),
        _ => None,
    }
}

pub(super) fn run_if_requested(args: &[String]) -> Option<i32> {
    let (global, command_args) = parse_globals(args).ok()?;
    let rest = command_args.strip_prefix(&["app-pane".to_string()][..])?;
    let mut output = global.output;
    let rest: Vec<String> = rest
        .iter()
        .filter(|word| match word.as_str() {
            "--json" => {
                output = OutputMode::Json;
                false
            }
            _ => true,
        })
        .cloned()
        .collect();
    match parse(&rest)? {
        Ok(Request::Help) => {
            println!("{USAGE}");
            Some(0)
        }
        Ok(Request::List) => Some(list(output)),
        Err(usage) => {
            eprintln!("{usage}");
            Some(2)
        }
    }
}

fn list(output: OutputMode) -> i32 {
    let windows = match offered_windows() {
        Ok(windows) => windows,
        Err(why) => {
            eprintln!("cmux app-pane list: {why}");
            return 1;
        }
    };
    match output {
        OutputMode::Json | OutputMode::JsonLines => println!("{}", json_of(&windows)),
        OutputMode::Quiet => {}
        OutputMode::Human => print!("{}", table(&windows)),
    }
    0
}

/// The windows as `[{id, app, bundle, title, width, height}]` (pure).
pub(super) fn json_of(windows: &[OfferedWindow]) -> Value {
    Value::Array(
        windows
            .iter()
            .map(|w| {
                json!({"id": w.id, "app": w.app, "bundle": w.bundle, "title": w.title,
                       "width": w.width, "height": w.height})
            })
            .collect(),
    )
}

/// One line per window, `ID  APP  WxH  TITLE`, or a line saying there is none (pure).
pub(super) fn table(windows: &[OfferedWindow]) -> String {
    if windows.is_empty() {
        return format!("{}\n", app_pane::ResolveError::NoWindows);
    }
    let app_width =
        windows.iter().map(|w| w.app.as_deref().unwrap_or("-").chars().count()).max().unwrap_or(1);
    let mut out = String::new();
    for w in windows {
        let app = w.app.as_deref().unwrap_or("-");
        let size = format!("{}x{}", w.width, w.height);
        out.push_str(&format!("{:<10}  {app:<app_width$}  {size:<9}  {}\n", w.id, w.title));
    }
    out
}

#[cfg(target_os = "macos")]
fn offered_windows() -> Result<Vec<OfferedWindow>, String> {
    use cmux_computer_use::Desktop as _;
    let desktop = cmux_computer_use::platform::open()?;
    let apps = desktop.list_apps().map_err(|e| e.to_string())?;
    let windows = desktop.list_windows().map_err(|e| e.to_string())?;
    let own = own_pids();
    Ok(windows
        .into_iter()
        .filter_map(|w| {
            let id = w.id.parse::<u32>().ok()?;
            let pid = i32::try_from(w.pid).ok()?;
            let bundle = (!w.app_id.is_empty()).then(|| w.app_id.clone());
            if !app_pane::offered(w.on_screen, 0, Some(&w.title), pid, bundle.as_deref(), &own) {
                return None;
            }
            let app = apps.iter().find(|a| a.pid == w.pid).map(|a| a.name.clone());
            Some(OfferedWindow {
                id,
                app,
                bundle,
                title: w.title,
                width: w.frame.width.round().max(0.0) as u32,
                height: w.frame.height.round().max(0.0) as u32,
            })
        })
        .collect())
}

#[cfg(not(target_os = "macos"))]
fn offered_windows() -> Result<Vec<OfferedWindow>, String> {
    Err("an app pane shows a Mac's windows; this machine is not a Mac".into())
}

/// This process and the one that ran it (a cmux terminal's shell, or the app).
#[cfg(target_os = "macos")]
fn own_pids() -> Vec<i32> {
    // SAFETY: getppid takes no arguments and cannot fail.
    let parent = unsafe { libc::getppid() };
    vec![std::process::id() as i32, parent]
}

#[cfg(test)]
#[path = "app_pane_tests.rs"]
mod tests;
