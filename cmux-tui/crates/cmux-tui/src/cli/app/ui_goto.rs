//! `cmux ui goto <route>[/<variant>]`, `cmux ui routes`, `cmux ui where`: put the app on one
//! screen in one named state, at one window size, and screenshot exactly that.
//!
//! Leo (2026-12-08), on agents' proof shots: "our screenshots ... don't even take any useful
//! screenshots other than the intro screen of chief. like. you guys need to be able to directly go
//! form one place to the other."
//!
//! A route is data, not code: `ui_goto/routes.json` (embedded here; `cmux ui routes --json` prints
//! it) names each screen as `SCENE[/VARIANT]`, the same ids the UI gallery uses
//! (scripts/cmux-next/ui-preview-worker.py's scenes, `cmux-ui-gallery --list`), and lists how to
//! get there as steps the app already serves: a `cmux` verb (`tab new-page`, `agent new-chat`,
//! `action run openSettings --setting KEY`), run as this same binary with the caller's own
//! socket flags, or one control-socket request (`debug.agent_pane` `seed_rows` for a chat
//! fixture, `debug.home.drive` for a Chief profile tab). Terminal workspace steps use public
//! actions and read the app's topology before directing a split to the selected pane.
//!
//! After its steps `goto` reads where the app is (`debug.update_surfaces` `state`: the window's
//! top page and the selected tab's internal page) until the route's `screen` holds, and fails with
//! `ui.wrong_screen` when it does not: a shot is never Chief Home unless the route is Chief. A
//! route with no `screen` expects anything but Home. Then `--shot PATH` writes the window
//! (`debug.window_snapshot`, or the route's own capture method for a panel outside the window,
//! the palette's) and `PATH.json` beside it with the route, the variant and where the app was,
//! which the proof checks read (scripts/ci/ui_shot_check.py).
//!
//! Fixtures, the size, the readback and the shot are DEBUG control methods: a tagged DEV build
//! (`CMUX_TAG=... cmux ui goto ...`, or the app a tour launched). On a release build the steps
//! that are plain verbs still run, the debug ones are skipped and the result says `verified:
//! false`.

use std::path::{Path, PathBuf};
use std::process::Command as Process;
use std::time::{Duration, Instant};

use serde::{Deserialize, Serialize};
use serde_json::{Map, Value, json};

use super::super::{GlobalArgs, OutputMode};
use super::UsageError;
use crate::app_identity::is_debug_bundle;

#[cfg(test)]
mod tests;

/// The route table: `SCENE[/VARIANT]` ids, their steps and the screen each must show.
pub(crate) static ROUTES_JSON: cmux_embed::PackedStr =
    cmux_embed::packed_str!(include_str!("ui_goto/routes.json"));

/// Each control request; a fixture seed (`seed_rows` of a long chat) can take seconds.
const STEP_TIMEOUT: Duration = Duration::from_secs(45);
/// How long the screen may take to become the route's after its last step.
const ARRIVE_DEADLINE: Duration = Duration::from_secs(15); // timeout: ui goto yields if the requested route never arrives
const ARRIVE_POLL: Duration = Duration::from_millis(250);
/// A window shot waits for the main actor, which a loaded capture Mac holds past 2 s.
const SHOT_TIMEOUT: Duration = Duration::from_secs(40);
const DEFAULT_SETTLE: f64 = 0.8;
const MAX_REPEAT: u32 = 60;

/// A parsed `cmux ui` command.
#[derive(Debug, Clone, PartialEq)]
pub(crate) enum Command {
    Help,
    Routes,
    Where,
    Goto(Goto),
}

/// `cmux ui goto`.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct Goto {
    pub route: String,
    pub variant: Option<String>,
    pub size: Option<(u32, u32)>,
    pub appearance: Option<String>,
    pub shot: Option<PathBuf>,
    /// `--dry-run`: print the plan (every step, in order) and touch nothing.
    pub dry_run: bool,
    /// `--no-verify`: shoot whatever shows (a screen with no readback yet).
    pub no_verify: bool,
}

pub(crate) const USAGE: &str = "\
usage: cmux ui goto <route>[/<variant>] [--state VARIANT] [--size WxH] [--appearance light|dark]
                    [--shot PATH] [--dry-run] [--no-verify]
       cmux ui routes [--json]     every route, its variants and the screen it must show
       cmux ui where  [--json]     what the app shows now (top page, selected page)

Puts the app on one screen in one named state and, with --shot, writes that window as PNG and
PATH.json (route, variant, where). Fails (exit 1, ui.wrong_screen) when the app does not reach
the route's screen, so a proof shot is never the Chief intro by accident.
Fixtures, --size, --appearance, the readback and --shot need a DEV or tagged build.

  cmux ui goto agent-chat/worked-turn --size 1440x900 --shot /tmp/chat.png
  cmux ui goto settings/general-tabs --appearance dark --shot /tmp/settings.png
  cmux ui goto sidebar/sessions-12 --shot /tmp/sidebar.png";

/// `args` follow `ui`.
pub(crate) fn parse(args: &[String]) -> Result<Command, UsageError> {
    let Some((verb, rest)) = args.split_first() else { return Ok(Command::Help) };
    let rest: Vec<&str> =
        rest.iter().map(String::as_str).filter(|word| *word != "--json").collect();
    match verb.as_str() {
        "help" | "--help" | "-h" => Ok(Command::Help),
        "routes" | "list" if rest.is_empty() => Ok(Command::Routes),
        "where" if rest.is_empty() => Ok(Command::Where),
        "goto" | "go" => parse_goto(&rest).map(Command::Goto),
        _ => Err(UsageError::new(USAGE)),
    }
}

fn parse_goto(args: &[&str]) -> Result<Goto, UsageError> {
    let mut goto = Goto {
        route: String::new(),
        variant: None,
        size: None,
        appearance: None,
        shot: None,
        dry_run: false,
        no_verify: false,
    };
    let mut index = 0;
    while let Some(&word) = args.get(index) {
        index += 1;
        let (flag, inline) = match word.split_once('=') {
            Some((flag, value)) if flag.starts_with("--") => (flag, Some(value)),
            _ => (word, None),
        };
        let mut value = || -> Result<String, UsageError> {
            if let Some(value) = inline {
                return Ok(value.to_owned());
            }
            let value = args
                .get(index)
                .ok_or_else(|| UsageError::new(format!("cmux ui goto: {flag} needs a value")))?;
            index += 1;
            Ok((*value).to_owned())
        };
        match flag {
            "--state" | "--variant" => goto.variant = Some(value()?),
            "--size" => goto.size = Some(parse_size(&value()?)?),
            "--appearance" => {
                let mode = value()?;
                if !matches!(mode.as_str(), "light" | "dark" | "system") {
                    return Err(UsageError::new(
                        "cmux ui goto: --appearance is light, dark or system",
                    ));
                }
                goto.appearance = Some(mode);
            }
            "--shot" | "--out" => goto.shot = Some(PathBuf::from(value()?)),
            "--dry-run" => goto.dry_run = true,
            "--no-verify" => goto.no_verify = true,
            _ if word.starts_with('-') => {
                return Err(UsageError::new(format!(
                    "cmux ui goto: unknown option {word}\n{USAGE}"
                )));
            }
            _ if goto.route.is_empty() => goto.route = word.to_owned(),
            _ => {
                return Err(UsageError::new(format!(
                    "cmux ui goto: one route, got {word} too\n{USAGE}"
                )));
            }
        }
    }
    if goto.route.is_empty() {
        return Err(UsageError::new(USAGE));
    }
    Ok(goto)
}

/// `1440x900` (also `1440,900`).
pub(crate) fn parse_size(text: &str) -> Result<(u32, u32), UsageError> {
    let bad =
        || UsageError::new(format!("cmux ui goto: --size is WIDTHxHEIGHT in points, got {text}"));
    let (width, height) = text.split_once(['x', 'X', ',']).ok_or_else(bad)?;
    let width: u32 = width.trim().parse().map_err(|_| bad())?;
    let height: u32 = height.trim().parse().map_err(|_| bad())?;
    if !(320..=8000).contains(&width) || !(240..=8000).contains(&height) {
        return Err(bad());
    }
    Ok((width, height))
}

/// The parsed route table.
pub(crate) fn table() -> Value {
    // The table is compiled in and tests::table_is_well_formed proves it parses; a table that
    // did not would read as no routes (every goto says unknown route), not end the CLI.
    serde_json::from_str(&ROUTES_JSON.inflate()).unwrap_or(Value::Null)
}

/// One step of a plan, in order.
#[derive(Debug, Clone, PartialEq)]
pub(crate) enum Step {
    /// `cmux <words>`, as this binary with the caller's socket flags.
    Cmux {
        words: Vec<String>,
        wait: f64,
    },
    /// One control request.
    Rpc {
        method: String,
        params: Value,
        wait: f64,
    },
    TerminalWorkspace {
        workspace: TerminalWorkspace,
        wait: f64,
    },
}

#[derive(Debug, Clone, PartialEq, Deserialize, Serialize)]
pub(crate) struct TerminalWorkspace {
    name: String,
    #[serde(default)]
    splits: Vec<SplitDirection>,
}

#[derive(Debug, Clone, Copy, PartialEq, Deserialize, Serialize)]
#[serde(rename_all = "lowercase")]
enum SplitDirection {
    Right,
    Down,
}

impl Step {
    fn is_debug(&self) -> bool {
        match self {
            Step::Rpc { method, .. } => method.starts_with("debug."),
            Step::Cmux { words, .. } => {
                words.first().is_some_and(|word| word == "app")
                    && words.get(1).is_some_and(|word| word == "call")
            }
            Step::TerminalWorkspace { .. } => false,
        }
    }

    fn json(&self) -> Value {
        match self {
            Step::Cmux { words, wait } => json!({ "cmux": words, "wait": wait }),
            Step::Rpc { method, params, wait } => {
                json!({ "rpc": { "method": method, "params": params }, "wait": wait })
            }
            Step::TerminalWorkspace { workspace, wait } => {
                json!({ "terminal_workspace": workspace, "wait": wait })
            }
        }
    }
}

/// What one goto does: its steps, the screen it must show and how to shoot it.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct Plan {
    pub id: String,
    pub route: String,
    pub variant: Option<String>,
    pub size: (u32, u32),
    pub steps: Vec<Step>,
    /// `top_page`, `page`, `not_top_page`: see [`screen_holds`].
    pub screen: Map<String, Value>,
    pub settle: f64,
    /// The capture method and its params (`{path}` is the shot's path).
    pub shot_method: String,
    pub shot_params: Value,
    pub gallery: Vec<String>,
}

/// The route and variant `id` names (`agent-chat/worked-turn`, or `agent-chat` with `--state`).
pub(crate) fn plan(table: &Value, goto: &Goto) -> Result<Plan, UsageError> {
    let routes = table.get("routes").and_then(Value::as_array).cloned().unwrap_or_default();
    let find = |id: &str| {
        routes.iter().find(|route| route.get("id").and_then(Value::as_str) == Some(id)).cloned()
    };
    // A whole id first (a scene whose own name has a slash), then SCENE/VARIANT at the last slash.
    let (route, variant) = match find(&goto.route) {
        Some(route) => (route, goto.variant.clone()),
        None => {
            let (scene, variant) =
                goto.route.rsplit_once('/').ok_or_else(|| unknown(&goto.route, &routes))?;
            if goto.variant.as_deref().is_some_and(|given| given != variant) {
                return Err(UsageError::new(format!(
                    "cmux ui goto: {} names variant {variant} and --state another",
                    goto.route
                )));
            }
            (find(scene).ok_or_else(|| unknown(&goto.route, &routes))?, Some(variant.to_owned()))
        }
    };
    let id = route.get("id").and_then(Value::as_str).unwrap_or_default().to_owned();
    let variant =
        variant.or_else(|| route.get("default_variant").and_then(Value::as_str).map(str::to_owned));
    let mut steps = Vec::new();
    let size =
        goto.size.or_else(|| size_of(&route)).or_else(|| size_of(table)).unwrap_or((1440, 900));
    steps.push(Step::Rpc {
        method: "debug.window_frame".into(),
        params: json!({ "frame": [80, 80, size.0, size.1] }),
        wait: 0.3,
    });
    if let Some(mode) = &goto.appearance {
        steps.push(Step::Rpc {
            method: "debug.appearance".into(),
            params: json!({ "mode": mode }),
            wait: 0.5,
        });
    }
    steps.extend(read_steps(route.get("steps"), None)?);
    let mut screen = route.get("screen").and_then(Value::as_object).cloned().unwrap_or_default();
    let mut settle = route.get("settle").and_then(Value::as_f64).unwrap_or(DEFAULT_SETTLE);
    let mut shot = route.get("shot").cloned();
    if let Some(name) = &variant {
        let (body, count) = variant_body(&route, name).ok_or_else(|| {
            UsageError::new(format!(
                "cmux ui goto: {id} has no variant {name}; it has {}",
                variant_names(&route).join(", ")
            ))
        })?;
        steps.extend(read_steps(body.get("steps"), count)?);
        if let Some(own) = body.get("screen").and_then(Value::as_object) {
            screen = own.clone();
        }
        if let Some(own) = body.get("settle").and_then(Value::as_f64) {
            settle = own;
        }
        if let Some(own) = body.get("shot") {
            shot = Some(own.clone());
        }
    }
    let shot_method = shot
        .as_ref()
        .and_then(|shot| shot.get("method"))
        .and_then(Value::as_str)
        .unwrap_or("debug.window_snapshot")
        .to_owned();
    let shot_params = shot
        .as_ref()
        .and_then(|shot| shot.get("params"))
        .cloned()
        .unwrap_or_else(|| json!({ "path": "{path}" }));
    let gallery = route
        .get("gallery")
        .and_then(Value::as_array)
        .map(|ids| ids.iter().filter_map(Value::as_str).map(str::to_owned).collect())
        .unwrap_or_default();
    Ok(Plan {
        id,
        route: goto.route.clone(),
        variant,
        size,
        steps,
        screen,
        settle,
        shot_method,
        shot_params,
        gallery,
    })
}

fn unknown(id: &str, routes: &[Value]) -> UsageError {
    let names: Vec<&str> =
        routes.iter().filter_map(|route| route.get("id").and_then(Value::as_str)).collect();
    UsageError::new(format!(
        "cmux ui goto: no route {id}; routes: {} (cmux ui routes)",
        names.join(", ")
    ))
}

fn size_of(value: &Value) -> Option<(u32, u32)> {
    let size = value.get("size")?.as_array()?;
    let width = u32::try_from(size.first()?.as_u64()?).ok()?;
    let height = u32::try_from(size.get(1)?.as_u64()?).ok()?;
    Some((width, height))
}

/// A variant by name: an exact key, or a counted one (`sessions-{n}` matches `sessions-12`).
fn variant_body(route: &Value, name: &str) -> Option<(Value, Option<u32>)> {
    let variants = route.get("variants")?.as_object()?;
    if let Some(body) = variants.get(name) {
        let count =
            body.get("repeat").and_then(|repeat| repeat.get("default")).and_then(Value::as_u64);
        return Some((body.clone(), count.and_then(|count| u32::try_from(count).ok())));
    }
    variants.iter().find_map(|(key, body)| {
        let (prefix, suffix) = key.split_once("{n}")?;
        let digits = name.strip_prefix(prefix)?.strip_suffix(suffix)?;
        let count: u32 = digits.parse().ok()?;
        let max = body
            .get("repeat")
            .and_then(|repeat| repeat.get("max"))
            .and_then(Value::as_u64)
            .unwrap_or(u64::from(MAX_REPEAT));
        (u64::from(count) <= max.min(u64::from(MAX_REPEAT))).then(|| (body.clone(), Some(count)))
    })
}

pub(crate) fn variant_names(route: &Value) -> Vec<String> {
    route
        .get("variants")
        .and_then(Value::as_object)
        .map(|variants| variants.keys().cloned().collect())
        .unwrap_or_default()
}

/// A route's or variant's `steps`. A step with `"each": true` runs once per `{i}` in 1..=count.
fn read_steps(steps: Option<&Value>, count: Option<u32>) -> Result<Vec<Step>, UsageError> {
    let mut out = Vec::new();
    for step in steps.and_then(Value::as_array).into_iter().flatten() {
        let times = if step.get("each").and_then(Value::as_bool) == Some(true) {
            count.unwrap_or(1)
        } else {
            1
        };
        for index in 1..=times.max(1) {
            out.push(read_step(step, index)?);
        }
    }
    Ok(out)
}

fn read_step(step: &Value, index: u32) -> Result<Step, UsageError> {
    let wait = step.get("wait").and_then(Value::as_f64).unwrap_or(0.5);
    let fill = |text: &str| text.replace("{i}", &index.to_string());
    if let Some(words) = step.get("cmux").and_then(Value::as_array) {
        let words = words.iter().filter_map(Value::as_str).map(fill).collect();
        return Ok(Step::Cmux { words, wait });
    }
    if let Some(rpc) = step.get("rpc") {
        let method = rpc.get("method").and_then(Value::as_str).unwrap_or_default().to_owned();
        let params = serde_json::from_str(&fill(
            &rpc.get("params").cloned().unwrap_or_else(|| json!({})).to_string(),
        ))
        .unwrap_or_else(|_| json!({}));
        return Ok(Step::Rpc { method, params, wait });
    }
    if let Some(workspace) = step.get("terminal_workspace") {
        let workspace = serde_json::from_value(workspace.clone()).map_err(|error| {
            UsageError::new(format!("cmux ui: invalid terminal workspace: {error}"))
        })?;
        return Ok(Step::TerminalWorkspace { workspace, wait });
    }
    Err(UsageError::new(format!(
        "cmux ui: a route step needs `cmux`, `rpc` or `terminal_workspace`: {step}"
    )))
}

/// Where the app is: the window's top page (`home`, `page:ID`, or empty) and the internal page
/// of the focused pane's selected tab (empty for a terminal, chat or browser tab).
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(crate) struct Where {
    pub top_page: String,
    pub selected_page: String,
}

impl Where {
    pub(crate) fn from_state(state: &Value) -> Self {
        let text =
            |key: &str| state.get(key).and_then(Value::as_str).unwrap_or_default().to_owned();
        Self { top_page: text("topPage"), selected_page: text("selectedPage") }
    }

    /// Chief Home's own screen: what a launch shows, and what Leo's "intro screen of chief" is.
    pub(crate) fn is_chief_home(&self) -> bool {
        self.top_page == "home"
    }

    fn json(&self) -> Value {
        json!({ "top_page": self.top_page, "selected_page": self.selected_page, "chief_home": self.is_chief_home() })
    }
}

/// Whether `at` is the route's screen. `top_page`: equal; `not_top_page`: different; `page`: a
/// substring of the top page or the selected page (`settings` matches `page:cmux.settings`). An
/// empty expectation is "anything but Chief Home".
pub(crate) fn screen_holds(screen: &Map<String, Value>, at: &Where) -> bool {
    let text = |key: &str| screen.get(key).and_then(Value::as_str);
    if screen.is_empty() {
        return !at.is_chief_home();
    }
    if let Some(top) = text("top_page")
        && at.top_page != top
    {
        return false;
    }
    if let Some(not) = text("not_top_page")
        && at.top_page == not
    {
        return false;
    }
    if let Some(page) = text("page")
        && !at.top_page.contains(page)
        && !at.selected_page.contains(page)
    {
        return false;
    }
    true
}

pub(crate) fn run(global: &GlobalArgs, command: &Command) -> i32 {
    match command {
        Command::Help => {
            println!("{USAGE}");
            0
        }
        Command::Routes => {
            super::super::wire::print_local_success(&routes_report(&table()), global.output)
        }
        Command::Where => match Session::open(global) {
            Ok(mut session) => match session.where_now() {
                Ok(at) => super::super::wire::print_local_success(&at.json(), global.output),
                Err(error) => super::failure("ui.unverified", &error, global.output, 1),
            },
            Err(code) => code,
        },
        Command::Goto(goto) => run_goto(global, goto),
    }
}

/// `cmux ui routes`: each id, its variants, the screen it must show, its gallery ids.
pub(crate) fn routes_report(table: &Value) -> Value {
    let routes: Vec<Value> = table
        .get("routes")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .map(|route| {
            json!({
                "id": route.get("id"),
                "title": route.get("title"),
                "variants": variant_names(route),
                "default_variant": route.get("default_variant"),
                "screen": route.get("screen"),
                "gallery": route.get("gallery"),
                "paths": route.get("paths"),
            })
        })
        .collect();
    json!({ "schema": table.get("schema"), "routes": routes })
}

fn run_goto(global: &GlobalArgs, goto: &Goto) -> i32 {
    let output = global.output;
    let plan = match plan(&table(), goto) {
        Ok(plan) => plan,
        Err(error) => return super::failure("usage.invalid", &error.0, output, 2),
    };
    if goto.dry_run {
        return super::super::wire::print_local_success(&plan_json(&plan), output);
    }
    let started = Instant::now();
    let mut session = match Session::open(global) {
        Ok(session) => session,
        Err(code) => return code,
    };
    let mut ran = Vec::new();
    let mut skipped = Vec::new();
    for step in &plan.steps {
        if step.is_debug() && !session.debug {
            skipped.push(step.json());
            continue;
        }
        let begun = Instant::now();
        if let Err(error) = session.step(step) {
            let details = json!({ "route": plan.id, "variant": plan.variant, "step": step.json(), "ran": ran });
            return fail(
                "ui.step_failed",
                &format!("cmux ui goto {}: {error}", plan.route),
                details,
                output,
            );
        }
        ran.push(json!({ "step": step.json(), "ms": begun.elapsed().as_millis() as u64 }));
        pause(match step {
            Step::Cmux { wait, .. }
            | Step::Rpc { wait, .. }
            | Step::TerminalWorkspace { wait, .. } => *wait,
        });
    }
    let (at, verified) = if !session.debug || goto.no_verify {
        (session.where_now().ok(), false)
    } else {
        match session.arrive(&plan.screen) {
            Ok(at) => (Some(at), true),
            Err((at, error)) => {
                let details = json!({
                    "route": plan.id, "variant": plan.variant, "expected": plan.screen,
                    "where": at.as_ref().map(Where::json), "ran": ran,
                });
                return fail(
                    "ui.wrong_screen",
                    &format!("cmux ui goto {}: {error}", plan.route),
                    details,
                    output,
                );
            }
        }
    };
    pause(plan.settle);
    let mut result = json!({
        "route": plan.id,
        "variant": plan.variant,
        "size": [plan.size.0, plan.size.1],
        "where": at.as_ref().map(Where::json),
        "verified": verified,
        "steps": ran.len(),
        "skipped_debug_steps": skipped,
        "gallery": plan.gallery,
    });
    if let Some(path) = &goto.shot {
        match session.shoot(&plan, path) {
            Ok(shot) => {
                if let Some(obj) = result.as_object_mut() {
                    obj.insert("shot".into(), shot);
                }
                let sidecar = sidecar_path(path);
                let _ = std::fs::write(
                    &sidecar,
                    format!("{}\n", serde_json::to_string_pretty(&result).unwrap_or_default()),
                );
                if let Some(obj) = result.as_object_mut() {
                    obj.insert("sidecar".into(), json!(sidecar.display().to_string()));
                }
            }
            Err(error) => {
                return fail(
                    "ui.shot_failed",
                    &format!("cmux ui goto {}: {error}", plan.route),
                    result,
                    output,
                );
            }
        }
    }
    if let Some(obj) = result.as_object_mut() {
        obj.insert("ms".into(), json!(started.elapsed().as_millis() as u64));
    }
    super::super::wire::print_local_success(&result, output)
}

pub(crate) fn plan_json(plan: &Plan) -> Value {
    json!({
        "route": plan.id,
        "variant": plan.variant,
        "size": [plan.size.0, plan.size.1],
        "steps": plan.steps.iter().map(Step::json).collect::<Vec<_>>(),
        "screen": plan.screen,
        "shot": { "method": plan.shot_method, "params": plan.shot_params },
        "gallery": plan.gallery,
    })
}

/// `shot.png` → `shot.png.json`.
pub(crate) fn sidecar_path(path: &Path) -> PathBuf {
    let mut name = path.as_os_str().to_owned();
    name.push(".json");
    PathBuf::from(name)
}

fn pause(seconds: f64) {
    if seconds > 0.0 {
        std::thread::sleep(Duration::from_secs_f64(seconds.min(30.0)));
    }
}

fn fail(code: &str, message: &str, details: Value, output: OutputMode) -> i32 {
    let error = json!({ "code": code, "message": message, "details": details, "retryable": false });
    super::super::wire::print_local_error(&error, output, 1)
}

fn selected_terminal_pane<'a>(
    topology: &'a Value,
    workspace: &str,
    pane_count: usize,
) -> Option<&'a str> {
    let focus = &topology["focus"];
    if focus["workspace"].as_str()? != workspace {
        return None;
    }
    let focused = focus["pane"].as_str()?;
    let workspace =
        topology["workspaces"].as_array()?.iter().find(|entry| entry["id"] == workspace)?;
    let panes = workspace["screens"].as_array()?.iter().find_map(|screen| {
        let panes = screen["panes"].as_array()?;
        panes.iter().any(|pane| pane["id"] == focused).then_some(panes)
    })?;
    if panes.len() != pane_count {
        return None;
    }
    panes
        .iter()
        .all(|pane| {
            pane["tabs"].as_array().is_some_and(|tabs| {
                tabs.iter().any(|tab| {
                    tab["id"] == pane["selected_tab"]
                        && tab["kind"] == "terminal"
                        && tab["terminal"].as_str().is_some_and(|id| id.starts_with("term_"))
                })
            })
        })
        .then_some(focused)
}

/// One app connection for the run, and the caller's flags for the verbs it runs as itself.
struct Session<'a> {
    global: &'a GlobalArgs,
    stream: std::os::unix::net::UnixStream,
    debug: bool,
}

impl<'a> Session<'a> {
    fn open(global: &'a GlobalArgs) -> Result<Self, i32> {
        let mut stream = match super::connect_command(global) {
            Ok(stream) => stream,
            Err(error) => {
                return Err(super::super::wire::print_local_error(&error, global.output, 3));
            }
        };
        let debug =
            match super::exchange(&mut stream, "system.identify", json!({}), super::READ_TIMEOUT) {
                Ok(Ok(identity)) => is_debug_bundle(
                    identity.get("bundle_id").and_then(Value::as_str).unwrap_or_default(),
                ),
                Ok(Err(error)) => {
                    return Err(super::super::wire::print_local_error(&error, global.output, 1));
                }
                Err(error) => {
                    return Err(super::failure("app.transport", &error, global.output, 3));
                }
            };
        Ok(Self { global, stream, debug })
    }

    fn request(&mut self, method: &str, params: Value, timeout: Duration) -> Result<Value, String> {
        let mut params = match params {
            Value::Object(params) => params,
            _ => Map::new(),
        };
        params.insert("origin".into(), json!(super::action_origin()));
        match super::exchange(&mut self.stream, method, Value::Object(params), timeout) {
            Ok(Ok(value)) => {
                // A fixture answers `{error}` or `{ok: false}` rather than a control error.
                if let Some(error) = value.get("error").filter(|error| !error.is_null()) {
                    return Err(format!("{method}: {error}"));
                }
                if value.get("ok").and_then(Value::as_bool) == Some(false) {
                    return Err(format!("{method}: {value}"));
                }
                Ok(value)
            }
            Ok(Err(error)) => Err(format!(
                "{method}: {}",
                error.get("message").and_then(Value::as_str).unwrap_or("the app refused it")
            )),
            Err(error) => Err(format!("{method}: {error}")),
        }
    }

    fn step(&mut self, step: &Step) -> Result<(), String> {
        match step {
            Step::Rpc { method, params, .. } => {
                self.request(method, params.clone(), STEP_TIMEOUT).map(|_| ())
            }
            Step::Cmux { words, .. } => {
                let words: Vec<_> = words.iter().map(String::as_str).collect();
                self.cmux(&words).map(|_| ())
            }
            Step::TerminalWorkspace { workspace, .. } => self.terminal_workspace(workspace),
        }
    }

    /// `cmux WORDS` as this binary, with the caller's socket and session flags.
    fn cmux(&self, words: &[&str]) -> Result<Vec<u8>, String> {
        let exe = std::env::current_exe()
            .map_err(|error| format!("cmux {}: {error}", words.join(" ")))?;
        let mut process = Process::new(exe);
        process.args(global_flags(self.global)).arg("--json").args(words);
        let output =
            process.output().map_err(|error| format!("cmux {}: {error}", words.join(" ")))?;
        if output.status.success() {
            return Ok(output.stdout);
        }
        let said = String::from_utf8_lossy(if output.stderr.is_empty() {
            &output.stdout
        } else {
            &output.stderr
        });
        Err(format!(
            "cmux {} exited {}: {}",
            words.join(" "),
            output.status.code().unwrap_or(-1),
            said.trim()
        ))
    }

    fn terminal_workspace(&mut self, route: &TerminalWorkspace) -> Result<(), String> {
        let output =
            self.cmux(&["action", "run", "newTab", "--name", &route.name, "--focus", "--wait"])?;
        let created: Value = serde_json::from_slice(&output)
            .map_err(|error| format!("newTab returned invalid JSON: {error}"))?;
        let workspace = created
            .get("created")
            .and_then(Value::as_array)
            .into_iter()
            .flatten()
            .filter_map(Value::as_str)
            .find(|id| id.starts_with("ws_"))
            .ok_or("newTab did not report a created workspace")?;
        self.cmux(&[
            "action",
            "run",
            "goToWorkspace",
            "--workspace",
            workspace,
            "--focus",
            "--wait",
        ])?;

        let mut pane = self.read_terminal_pane(workspace, 1)?;
        for (index, direction) in route.splits.iter().enumerate() {
            let action = match direction {
                SplitDirection::Right => "splitRight",
                SplitDirection::Down => "splitDown",
            };
            // The caller's pane can still be the chat that invoked goto.
            self.cmux(&["action", "run", action, "--target", &pane, "--wait"])?;
            pane = self.read_terminal_pane(workspace, index + 2)?;
        }
        Ok(())
    }

    fn read_terminal_pane(&mut self, workspace: &str, panes: usize) -> Result<String, String> {
        let result = self.request("snapshot.get", json!({ "after": "sync" }), STEP_TIMEOUT)?;
        let topology = result.get("topology").unwrap_or(&Value::Null);
        selected_terminal_pane(topology, workspace, panes).map(str::to_owned).ok_or_else(|| {
            format!(
                "expected {workspace} with {panes} terminal pane(s) selected in the app, focus is {}",
                topology["focus"]
            )
        })
    }

    fn where_now(&mut self) -> Result<Where, String> {
        if !self.debug {
            return Err("the readback (debug.update_surfaces) needs a DEV or tagged build".into());
        }
        self.request("debug.update_surfaces", json!({ "action": "state" }), STEP_TIMEOUT)
            .map(|state| Where::from_state(&state))
    }

    /// Reads where the app is until `screen` holds or [`ARRIVE_DEADLINE`] passes.
    fn arrive(&mut self, screen: &Map<String, Value>) -> Result<Where, (Option<Where>, String)> {
        let deadline = Instant::now() + ARRIVE_DEADLINE;
        let mut last = None;
        loop {
            match self.where_now() {
                Ok(at) if screen_holds(screen, &at) => return Ok(at),
                Ok(at) => last = Some(at),
                Err(error) if Instant::now() >= deadline => return Err((last, error)),
                Err(_) => {}
            }
            if Instant::now() >= deadline {
                let shown = last.as_ref().map(|at| {
                    format!("top page {:?}, selected page {:?}", at.top_page, at.selected_page)
                });
                let expected = if screen.is_empty() {
                    "anything but Chief Home".to_owned()
                } else {
                    Value::Object(screen.clone()).to_string()
                };
                return Err((
                    last,
                    format!(
                        "the app shows {} after {} s, not {expected}",
                        shown.unwrap_or_default(),
                        ARRIVE_DEADLINE.as_secs()
                    ),
                ));
            }
            std::thread::sleep(ARRIVE_POLL);
        }
    }

    fn shoot(&mut self, plan: &Plan, path: &Path) -> Result<Value, String> {
        if !self.debug {
            return Err("--shot needs a DEV or tagged build (debug.window_snapshot)".into());
        }
        let absolute = if path.is_absolute() {
            path.to_path_buf()
        } else {
            std::env::current_dir().map_err(|error| error.to_string())?.join(path)
        };
        if let Some(parent) = absolute.parent() {
            std::fs::create_dir_all(parent)
                .map_err(|error| format!("{}: {error}", parent.display()))?;
        }
        let quoted = serde_json::to_string(&absolute.display().to_string()).unwrap_or_default();
        let params: Value =
            serde_json::from_str(&plan.shot_params.to_string().replace("\"{path}\"", &quoted))
                .unwrap_or_else(|_| json!({ "path": absolute.display().to_string() }));
        let shot = self.request(&plan.shot_method, params, SHOT_TIMEOUT)?;
        let written = std::fs::metadata(&absolute).map(|meta| meta.len()).unwrap_or(0);
        if written == 0 {
            return Err(format!("{} wrote no image at {}", plan.shot_method, absolute.display()));
        }
        Ok(
            json!({ "path": absolute.display().to_string(), "bytes": written, "method": plan.shot_method, "report": shot }),
        )
    }
}

/// The caller's own `--socket`, `--session`, `--machine` and `--app-socket`, for a verb run as
/// this binary: the same app and session the goto talks to.
pub(crate) fn global_flags(global: &GlobalArgs) -> Vec<String> {
    let mut flags = Vec::new();
    if let Some(socket) = &global.socket {
        flags.extend(["--socket".to_owned(), socket.display().to_string()]);
    }
    if let Some(session) = &global.session {
        flags.extend(["--session".to_owned(), session.clone()]);
    }
    if let Some(machine) = &global.machine {
        flags.extend(["--machine".to_owned(), machine.clone()]);
    }
    if let Some(app_socket) = &global.app_socket {
        flags.extend(["--app-socket".to_owned(), app_socket.display().to_string()]);
    }
    flags
}
