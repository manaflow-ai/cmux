//! `cmux ext shot [DIR] [--out PATH] [--json]`: one `ext dev --once` reload,
//! then what it rendered, two ways: the view's scene as a text outline (from
//! the load check's first scene, no window needed) and a PNG of the cmux
//! window that shows it (`cmux window screenshot`, the app's own capture: no
//! Screen Recording grant, no focus change). An agent reads the outline and
//! looks at the picture before it says the extension is done.
//!
//! `--record` also writes that scene's ops into `DIR/preview/scenes.json`, by
//! name (`cmux.widget/1 small`), keeping the file's other scenes: the recorded
//! scenes `ext publish` and registry review check for design warnings
//! (`design::listing`). A widget is rendered and recorded at every size it
//! declares. A write that fails is an error with its own exit code
//! (`exit::RECORD_FAILED`), so a script never goes on with stale scenes.
//!
//! The picture is taken by the same `cmux` in a child process
//! (`window screenshot --out PATH --json`), so it reaches the app the way a
//! person's `cmux window screenshot` does, with the same global options.
//!
//! A pane (`cmux.pane/1`) shows only once a tab opens it, so for a pane the
//! same child first runs `app open ID` (automation: no focus change). That
//! open is also what lets the caller's masked capture show its own pane: an
//! agent's capture shows a local development app's pane that the same session
//! opened, and masks every other app pane. The reply's `masked_app_panes` says
//! when the extension's pane is still grey, and why.

use std::path::{Path, PathBuf};

use serde_json::{Value, json};

use super::dev::{self, Outcome, Problem};
use super::{DevOptions, Field as _, exit};
use crate::cli::GlobalArgs;

/// `ext shot`'s options: the reload's, and where the PNG goes.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(in crate::cli) struct ShotOptions {
    pub dev: DevOptions,
    /// `--out PATH`; none: a temporary file the app picks (the reply names it).
    pub out: Option<PathBuf>,
    /// `--record`: write the scene into `preview/scenes.json`.
    pub record: bool,
    /// `--no-reload`: the running instance with its live state, no reload first.
    pub no_reload: bool,
}

/// Where `--record` writes, inside the extension folder.
pub(super) const RECORDED: &str = "preview/scenes.json";

/// `existing` (a recorded file, or nothing) with each of `scenes` set by name, as
/// `{name: {ops}}`; the other scenes stay. A file that is not an object of scenes
/// is replaced.
pub(super) fn record_into(existing: Option<Value>, scenes: &[(String, Value)]) -> Value {
    let mut file = match existing {
        Some(Value::Object(map)) => map,
        _ => serde_json::Map::new(),
    };
    for (name, ops) in scenes {
        file.insert(name.clone(), json!({ "ops": ops }));
    }
    Value::Object(file)
}

/// Writes the reload's scene into `dir/preview/scenes.json`; the file's path, or why not.
pub(super) fn record(dir: &Path, outcome: &Outcome) -> Result<PathBuf, String> {
    if outcome.recorded.is_empty() {
        return Err(
            "nothing to record: no view rendered (it draws no section, pane, widget or page)"
                .into(),
        );
    }
    let path = dir.join(RECORDED);
    let existing = std::fs::read_to_string(&path)
        .ok()
        .and_then(|text| serde_json::from_str::<Value>(&text).ok());
    let file = record_into(existing, &outcome.recorded);
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent)
            .map_err(|e| format!("cannot create {}: {e}", parent.display()))?;
    }
    let text = serde_json::to_string_pretty(&file).map_err(|e| e.to_string())? + "\n";
    std::fs::write(&path, text).map_err(|e| format!("cannot write {}: {e}", path.display()))?;
    Ok(path)
}

/// The picture `window screenshot` took: where, its size in pixels, and
/// the app panes it leaves grey (`masked_app_panes`: app id, why).
#[derive(Debug, Clone, PartialEq, Default)]
pub(super) struct Picture {
    pub path: String,
    pub width: Option<u64>,
    pub height: Option<u64>,
    pub masked_panes: Vec<(String, String)>,
}

/// The first value named `key` in `value`, depth first (the app's run reply
/// nests the capture's result under the run).
fn find<'a>(value: &'a Value, key: &str) -> Option<&'a Value> {
    match value {
        Value::Object(map) => {
            map.get(key).or_else(|| map.values().find_map(|child| find(child, key)))
        }
        Value::Array(items) => items.iter().find_map(|child| find(child, key)),
        _ => None,
    }
}

/// Reads `window screenshot --json`'s answer: the picture, or why there is none.
pub(super) fn picture_from(status: i32, stdout: &str, stderr: &str) -> Result<Picture, Problem> {
    let reply: Option<Value> = stdout
        .lines()
        .rev()
        .find_map(|line| serde_json::from_str(line.trim()).ok())
        .or_else(|| serde_json::from_str(stdout.trim()).ok());
    let path = reply.as_ref().and_then(|r| find(r, "path")).and_then(Value::as_str);
    if let (0, Some(path)) = (status, path) {
        let size = |key| reply.as_ref().and_then(|r| find(r, key)).and_then(Value::as_u64);
        let masked_panes = reply
            .as_ref()
            .and_then(|r| find(r, "masked_app_panes"))
            .and_then(Value::as_array)
            .into_iter()
            .flatten()
            .filter_map(|pane| {
                Some((
                    pane.field("app").as_str()?.to_string(),
                    pane.field("why").as_str().unwrap_or_default().to_string(),
                ))
            })
            .collect();
        return Ok(Picture {
            path: path.to_string(),
            width: size("width"),
            height: size("height"),
            masked_panes,
        });
    }
    let said = reply
        .as_ref()
        .and_then(|r| find(r, "reason").or_else(|| find(r, "message")))
        .and_then(Value::as_str)
        .map(str::to_string)
        .or_else(|| Some(stderr.trim().to_string()).filter(|s| !s.is_empty()))
        .unwrap_or_else(|| format!("cmux window screenshot ended with {status} and no picture"));
    Err(Problem::message(format!("no picture: {said}")))
}

/// A child's global words: the caller's but an output mode (the child's is
/// always `--json`, which another mode cannot join).
fn child_globals(globals: &[String]) -> Vec<String> {
    globals
        .iter()
        .filter(|word| !matches!(word.as_str(), "--json" | "--jsonl" | "--quiet"))
        .cloned()
        .collect()
}

/// The `app open` child's words, which open the extension's pane before the picture.
pub(super) fn open_argv(globals: &[String], app: &str) -> Vec<String> {
    let mut argv = child_globals(globals);
    argv.extend(["app".into(), "open".into(), app.into(), "--json".into()]);
    argv
}

/// The `window screenshot` child's words: the global ones, then the verb.
pub(super) fn screenshot_argv(globals: &[String], out: Option<&Path>) -> Vec<String> {
    let mut argv = child_globals(globals);
    argv.extend(["window".into(), "screenshot".into()]);
    if let Some(out) = out {
        argv.extend(["--out".into(), out.display().to_string()]);
    }
    argv.push("--json".into());
    argv
}

/// Runs this same `cmux` with `argv`.
fn child(argv: Vec<String>) -> Result<std::process::Output, Problem> {
    let exe = std::env::current_exe()
        .map_err(|error| Problem::message(format!("no picture: cannot find this cmux: {error}")))?;
    cmux_process::Command::new(exe)
        .args(argv)
        .stdin(cmux_process::Stdio::null())
        .output()
        .map_err(|error| Problem::message(format!("no picture: {error}")))
}

/// Why `app open`'s child did not open the pane, from its exit status and
/// words; none when it did.
pub(super) fn open_problem(app: &str, status: i32, stdout: &str, stderr: &str) -> Option<Problem> {
    if status == 0 {
        return None;
    }
    let said = stdout
        .lines()
        .rev()
        .find_map(|line| serde_json::from_str::<Value>(line.trim()).ok())
        .and_then(|r| find(&r, "reason").or_else(|| find(&r, "message")).cloned())
        .and_then(|v| v.as_str().map(str::to_string))
        .or_else(|| Some(stderr.trim().to_string()).filter(|s| !s.is_empty()))
        .unwrap_or_else(|| format!("it ended with {status}"));
    Some(Problem::message(format!("no picture: cmux app open {app} did not open its pane: {said}")))
}

/// Takes the picture with this same `cmux`, opening the pane of `pane_app` first.
fn take(
    globals: &[String],
    out: Option<&Path>,
    pane_app: Option<&str>,
) -> Result<Picture, Problem> {
    if let Some(app) = pane_app {
        let ran = child(open_argv(globals, app))?;
        if let Some(problem) = open_problem(
            app,
            ran.status.code().unwrap_or(1),
            &String::from_utf8_lossy(&ran.stdout),
            &String::from_utf8_lossy(&ran.stderr),
        ) {
            return Err(problem);
        }
    }
    let ran = child(screenshot_argv(globals, out))?;
    picture_from(
        ran.status.code().unwrap_or(1),
        &String::from_utf8_lossy(&ran.stdout),
        &String::from_utf8_lossy(&ran.stderr),
    )
}

/// The interfaces a window always shows once installed: the sidebar's. A
/// Session Info section shows only where a person opens it.
const ALWAYS_ON_SCREEN: [&str; 2] = ["cmux.section/1", "cmux.sidebar.rows/1"];

/// A pane: on screen once a tab opens it, which `ext shot` does (`app open`).
const PANE: &str = "cmux.pane/1";

/// The placement a window shows now, or once `ext shot` opens its pane:
/// installed, on, not hidden, in the sidebar or a pane (a preview mount
/// renders, but no window shows it). The sidebar comes first: it needs no
/// tab opened.
fn on_screen(outcome: &Outcome) -> Option<&Value> {
    if outcome.installed != Some(true) {
        return None;
    }
    let shown = |place: &&Value, interfaces: &[&str]| {
        place.field("shown").as_bool() == Some(true)
            && place.field("interface").as_str().is_some_and(|i| interfaces.contains(&i))
    };
    let placed = &outcome.placed;
    placed
        .iter()
        .find(|place| shown(place, &ALWAYS_ON_SCREEN))
        .or_else(|| placed.iter().find(|place| shown(place, &[PANE])))
}

/// The app whose pane `ext shot` opens before the picture: the extension's,
/// when the placement it pictures is its pane.
pub(super) fn pane_to_open(outcome: &Outcome) -> Option<&str> {
    on_screen(outcome)
        .filter(|place| place.field("interface").as_str() == Some(PANE))
        .and(outcome.app.as_deref())
}

/// Why the picture shows the extension's pane grey, with the step that
/// shows it; none when its pane is not masked.
fn masked_pane_note(outcome: &Outcome, picture: &Picture) -> Option<String> {
    let app = outcome.app.as_deref()?;
    let (_, why) = picture.masked_panes.iter().find(|(id, _)| id == app)?;
    Some(match why.as_str() {
        "no-caller" => "its pane is grey: the capture names no session (run it from a cmux terminal or agent), so it shows no app pane"
            .to_string(),
        "not-opened-by-caller" => format!(
            "its pane is grey: this session did not open it; cmux app open {app} from this session shows it in your captures"
        ),
        "not-dev-app" => "its pane is grey: only a local development app's pane (cmux ext dev) shows in an agent's capture"
            .to_string(),
        other => format!("its pane is grey ({other})"),
    })
}

/// Whether a window shows the extension now ([`on_screen`]).
pub(super) fn shown(outcome: &Outcome) -> bool {
    on_screen(outcome).is_some()
}

/// What `ext shot` prints and exits with, from the reload and the picture.
pub(super) fn report(
    outcome: &Outcome,
    dir: &Path,
    picture: Option<&Result<Picture, Problem>>,
    recorded: Option<&Result<PathBuf, String>>,
    json_out: bool,
) -> (String, i32) {
    let code = match picture {
        _ if !outcome.ok() => outcome.exit_code(),
        // Scenes that were asked for and not written: a script must not go on with stale ones.
        _ if matches!(recorded, Some(Err(_))) => exit::RECORD_FAILED,
        Some(Ok(_)) => exit::OK,
        _ => exit::SHOT_FAILED,
    };
    let not_shown = || {
        match &outcome.next {
        Some(next) => next.clone(),
        None if outcome.installed == Some(true) && outcome.placed.iter().any(|place| {
            place.field("interface").as_str().is_some_and(|i| ALWAYS_ON_SCREEN.contains(&i) || i == PANE)
        }) =>
        {
            "no window shows it now (it is hidden)".to_string()
        }
        None => "it is not in the sidebar or a pane, so no window shows it until it is opened; the outline is what it rendered".to_string(),
    }
    };
    if json_out {
        let mut value = outcome.to_json(dir);
        let shot = match picture {
            Some(Ok(p)) => {
                let mut shot = json!({ "path": p.path, "width": p.width, "height": p.height });
                if let Some(note) = masked_pane_note(outcome, p) {
                    shot["masked"] = json!(note);
                }
                shot
            }
            Some(Err(problem)) => json!({ "error": problem.text() }),
            None if outcome.ok() => json!({ "error": format!("no picture: {}", not_shown()) }),
            None => Value::Null,
        };
        if let Some(object) = value.as_object_mut() {
            object.insert("ok".into(), json!(code == exit::OK));
            object.insert("exitCode".into(), json!(code));
            if outcome.ok() && code == exit::RECORD_FAILED {
                object.insert("phase".into(), json!("record"));
            } else if outcome.ok() && code != exit::OK {
                object.insert("phase".into(), json!("shot"));
            }
            object.insert("shot".into(), shot);
            match recorded {
                Some(Ok(path)) => {
                    let names: Vec<&str> =
                        outcome.recorded.iter().map(|(n, _)| n.as_str()).collect();
                    object.insert("recordedScenes".into(), json!(names));
                    object.insert("recorded".into(), json!(path))
                }
                Some(Err(error)) => object.insert("recorded".into(), json!({ "error": error })),
                None => None,
            };
        }
        return (value.to_string(), code);
    }
    let mut text = outcome.line();
    if !outcome.scene.is_empty() {
        text.push_str(&format!("\nrendered {}:", outcome.probe.as_deref().unwrap_or("the view")));
        for line in &outcome.scene {
            text.push_str("\n  ");
            text.push_str(line);
        }
    }
    match picture {
        Some(Ok(p)) => {
            let size = match (p.width, p.height) {
                (Some(w), Some(h)) => format!(" ({w}x{h})"),
                _ => String::new(),
            };
            let place = on_screen(outcome)
                .and_then(|place| place.field("where").as_str())
                .map(|place| {
                    // A pane's place reads "a tab (...)"; the sidebar's "sidebar, ... region".
                    let the = if place.starts_with("a ") { "" } else { "the " };
                    format!("; the extension is in {the}{place}")
                })
                .unwrap_or_default();
            text.push_str(&format!("\npicture of the window{size}: {}{place}", p.path));
            if let Some(note) = masked_pane_note(outcome, p) {
                text.push_str(&format!("\n{note}"));
            }
        }
        Some(Err(problem)) => text.push_str(&format!("\n{}", problem.text())),
        None if outcome.ok() => text.push_str(&format!("\nno picture: {}", not_shown())),
        None => {}
    }
    match recorded {
        Some(Ok(path)) => {
            let names: Vec<&str> = outcome.recorded.iter().map(|(n, _)| n.as_str()).collect();
            let what = if names.len() == 1 {
                "the scene".to_string()
            } else {
                format!("{} scenes ({})", names.len(), names.join(", "))
            };
            text.push_str(&format!("\nrecorded {what} in {}", path.display()));
        }
        Some(Err(error)) => text.push_str(&format!("\nnot recorded: {error}")),
        None => {}
    }
    (text, code)
}

#[cfg(test)]
#[path = "pane_shot_tests.rs"]
mod pane_shot_tests;

/// `ext shot`: reload once, outline the scene, take the picture.
pub(super) fn run(
    global: &GlobalArgs,
    options: &ShotOptions,
    globals: &[String],
    json_out: bool,
) -> i32 {
    let dir = options.dev.dir.clone();
    let outcome = if options.no_reload {
        dev::running(global, &options.dev)
    } else {
        dev::once(global, &options.dev, true)
    };
    let picture = (outcome.ok() && shown(&outcome))
        .then(|| take(globals, options.out.as_deref(), pane_to_open(&outcome)));
    let recorded = (options.record && outcome.ok()).then(|| record(&dir, &outcome));
    let (text, code) = report(&outcome, &dir, picture.as_ref(), recorded.as_ref(), json_out);
    println!("{text}");
    code
}
