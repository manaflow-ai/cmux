//! Command execution, live settings read/write, and status reporting for `cmux wallpaper`.

use cmux_config::schema::{effective_value, recents_of};
use cmux_config::{Domains, FileRead, Schema, State};
use serde_json::{Map, Value, json};

use super::{
    BACKGROUND, DARK, DYNAMIC, Edit, Env, KEYS, LIGHT, LOCATION, Plan, RECENTS, ROTATION, Request,
    SCHEDULE, SystemPicture, mode_of, mode_words, plan, plan_recent, recent_choices,
    system_pictures, validate,
};
use crate::host::{GlobalArgs, OutputMode};

/// The block that sets the same values by hand in cmux-next.json.
fn raw_block(edits: &[Edit]) -> Value {
    let mut block = Map::new();
    for edit in edits {
        if let Edit::Set(key, value) = edit {
            block.insert((*key).to_string(), value.clone());
        }
    }
    Value::Object(block)
}

fn fail(global: &GlobalArgs, code: &str, message: String) -> i32 {
    crate::host::print_local_error(&json!({ "code": code, "message": message }), global.output, 1)
}

fn is_json(global: &GlobalArgs) -> bool {
    matches!(global.output, OutputMode::Json | OutputMode::JsonLines)
}

pub fn run(global: &GlobalArgs, prefix: &[String], request: Request) -> i32 {
    let env = Env::current();
    match &request {
        Request::Show => return show(global),
        Request::MacosDynamic { name: None, .. } => return list_dynamic(global, &env),
        Request::Recent { index: None } => return list_recent(global),
        _ => {}
    }
    if matches!(request, Request::Back | Request::Recent { .. }) {
        return run_recent(global, &request);
    }
    let plan = match plan(&request, &env).and_then(|plan| validate(&plan.edits).map(|()| plan)) {
        Ok(plan) => plan,
        Err(message) => return fail(global, "validation.invalid", message),
    };
    let edits = Value::Array(plan.edits.iter().map(Edit::to_json).collect());
    let mut command: Vec<String> = prefix.to_vec();
    command.push("--quiet".into());
    command.extend(["settings".into(), "edit".into(), edits.to_string()]);
    let code = crate::host::cli_run(&command, "");
    if code != 0 {
        let block = raw_block(&plan.edits);
        if !is_json(global) && block.as_object().is_some_and(|b| !b.is_empty()) {
            eprintln!(
                "To set it by hand, put these keys in {}:\n{}",
                cmux_config::config_path().display(),
                serde_json::to_string_pretty(&block).unwrap_or_default()
            );
        }
        return code;
    }
    print_done(global, &plan)
}

fn print_done(global: &GlobalArgs, plan: &Plan) -> i32 {
    if is_json(global) {
        let set: Map<String, Value> = plan
            .edits
            .iter()
            .map(|edit| match edit {
                Edit::Set(key, value) => ((*key).to_string(), value.clone()),
                Edit::Reset(key) | Edit::ResetUnchanged(key, _) => {
                    ((*key).to_string(), Value::Null)
                }
            })
            .collect();
        return crate::host::print_local_success(
            &json!({ "mode": plan.mode, "set": set, "summary": plan.summary }),
            global.output,
        );
    }
    println!("{}", plan.summary);
    0
}

/// `back` and `recent N`: read the background and its recents from the settings owner, then
/// write at that revision (`if_revision`), so a change made between the read and the write is
/// never overwritten. On a conflict it reads and plans once more.
fn run_recent(global: &GlobalArgs, request: &Request) -> i32 {
    let mut tries: u32 = 0;
    loop {
        tries = tries.saturating_add(1);
        let settings = configured(global);
        let Some(revision) = settings.revision else {
            return fail(
                global,
                "transport.unavailable",
                "cmux is not running: `cmux wallpaper back` and `recent` go through its settings"
                    .into(),
            );
        };
        let values = &settings.values;
        let current = values.get(BACKGROUND).and_then(Value::as_str).unwrap_or("none");
        let planned = plan_recent(
            request,
            current,
            &recents_of(values.get(RECENTS)),
            values.get(DYNAMIC).and_then(Value::as_str),
        )
        .and_then(|plan| validate(&plan.edits).map(|()| plan));
        let plan = match planned {
            Ok(plan) => plan,
            Err(message) => return fail(global, "validation.invalid", message),
        };
        match write_at(global, &plan.edits, revision) {
            Ok(()) => return print_done(global, &plan),
            Err(error) if tries == 1 && is_conflict(&error) => continue,
            Err(error) => return crate::host::print_local_error(&error, global.output, 1),
        }
    }
}

pub(crate) fn is_conflict(error: &Value) -> bool {
    error.get("code").and_then(Value::as_str) == Some("revision.conflict")
}

/// One `settings.edit` of `edits`, refused unless the settings are still at `revision`.
fn write_at(global: &GlobalArgs, edits: &[Edit], revision: u64) -> Result<(), Value> {
    let edits = Value::Array(edits.iter().map(Edit::to_json).collect());
    crate::host::wallpaper_settings_edit(global, edits, revision)
}

fn list_dynamic(global: &GlobalArgs, env: &Env) -> i32 {
    let pictures: Vec<SystemPicture> =
        system_pictures(&env.pictures).into_iter().filter(|p| p.dynamic.is_some()).collect();
    if is_json(global) {
        let items: Vec<Value> = pictures
            .iter()
            .map(|p| json!({ "name": p.name, "path": p.path, "follows": p.dynamic }))
            .collect();
        return crate::host::print_local_success(
            &json!({ "folder": env.pictures, "wallpapers": items }),
            global.output,
        );
    }
    if pictures.is_empty() {
        println!("no dynamic macOS wallpapers in {}", env.pictures.display());
        return 0;
    }
    println!("Dynamic macOS wallpapers (cmux wallpaper use-macos-dynamic NAME):");
    let width = pictures.iter().map(|p| p.name.len()).max().unwrap_or(0);
    for picture in &pictures {
        println!("  {:width$}  {}", picture.name, picture.dynamic.unwrap_or_default());
    }
    0
}

fn list_recent(global: &GlobalArgs) -> i32 {
    let settings = configured(global).values;
    let current = settings.get(BACKGROUND).and_then(Value::as_str).unwrap_or("none");
    let choices = recent_choices(current, &recents_of(settings.get(RECENTS)));
    if is_json(global) {
        return crate::host::print_local_success(
            &json!({ "current": current, "recent": choices }),
            global.output,
        );
    }
    println!("now: {current}");
    if choices.is_empty() {
        println!("no recent backgrounds yet: they are kept as the background changes");
        return 0;
    }
    println!("Recent backgrounds (cmux wallpaper recent N; back is 1):");
    for (index, id) in choices.iter().enumerate() {
        println!("  {:>2}  {id}", index.saturating_add(1));
    }
    0
}

/// The keys as cmux shows them, with the settings revision they were read at.
pub(crate) struct Configured {
    pub values: Map<String, Value>,
    pub revision: Option<u64>,
}

/// The configured keys as the settings owner holds them: each key's effective value (the theme
/// file, the user's file, team defaults and managed preferences over the schema default; a key
/// this build lacks is null), at the owner's revision. With no owner to ask, the file as this
/// CLI reads it, with no revision.
fn configured(global: &GlobalArgs) -> Configured {
    match crate::host::wallpaper_settings_snapshot(global) {
        Ok(snapshot) => from_snapshot(&snapshot),
        Err(()) => Configured { values: from_file(), revision: None },
    }
}

/// [`Configured`] from a `settings.snapshot` reply.
pub(crate) fn from_snapshot(snapshot: &Value) -> Configured {
    let revision = match snapshot.get("revision") {
        Some(Value::Number(number)) => number.as_u64(),
        Some(Value::String(text)) => text.parse().ok(),
        _ => None,
    };
    let effective = snapshot.get("effective").cloned().unwrap_or_else(|| json!({}));
    Configured { values: values_in(&effective), revision }
}

fn values_in(effective: &Value) -> Map<String, Value> {
    let schema = Schema::embedded();
    KEYS.iter()
        .map(|key| {
            let value = schema
                .row(key)
                .and_then(|row| effective_value(row, effective, &Domains::default()))
                .unwrap_or(Value::Null);
            ((*key).to_string(), value)
        })
        .collect()
}

fn from_file() -> Map<String, Value> {
    let path = cmux_config::config_path();
    let file = match std::fs::read_to_string(&path) {
        Ok(text) => FileRead::Text(text),
        Err(_) => FileRead::Text("{}".to_string()),
    };
    let state = State::new(
        Schema::embedded(),
        file,
        Default::default(),
        Default::default(),
        Default::default(),
        0,
    );
    values_in(&state.effective().root)
}

/// The keys `mode` reads, for the human `show`.
fn mode_keys(mode: &str) -> &'static [&'static str] {
    match mode {
        "appearance" => &[BACKGROUND, LIGHT, DARK],
        "schedule" => &[BACKGROUND, SCHEDULE, LOCATION],
        "dynamic" => &[BACKGROUND, DYNAMIC, LOCATION],
        "rotate" => &[BACKGROUND, ROTATION],
        "picture" => &[BACKGROUND, DYNAMIC],
        _ => &[BACKGROUND],
    }
}

/// What the running app shows: `{running, picture?, next_change?}`.
fn app_now(global: &GlobalArgs) -> Value {
    let Some(report) = crate::host::wallpaper_app_debug_themes(global) else {
        return json!({ "running": false });
    };
    let backdrop = report.pointer("/windows/0/backdrop").cloned();
    let field =
        |name: &str| backdrop.as_ref().and_then(|b| b.get(name)).filter(|v| v.is_string()).cloned();
    json!({
        "running": true,
        "picture": field("picture").unwrap_or(Value::Null),
        "next_change": field("next_change").unwrap_or(Value::Null),
    })
}

fn show(global: &GlobalArgs) -> i32 {
    let settings = configured(global).values;
    let background = settings.get(BACKGROUND).and_then(Value::as_str).unwrap_or("none");
    let mode = mode_of(background, settings.get(DYNAMIC).and_then(Value::as_str));
    let now = app_now(global);
    let file = cmux_config::config_path();
    if is_json(global) {
        return crate::host::print_local_success(
            &json!({ "mode": mode, "settings": settings, "app": now, "file": file }),
            global.output,
        );
    }
    println!("mode: {}", mode_words(mode));
    for key in mode_keys(mode) {
        let value = settings.get(*key).cloned().unwrap_or(Value::Null);
        let shown = if value.is_null() { "(unset)".to_string() } else { value.to_string() };
        println!("  {key} = {shown}");
    }
    let line = match (
        now.get("running").and_then(Value::as_bool),
        now.get("picture").and_then(Value::as_str),
    ) {
        (Some(false), _) => "now: cmux is not running".to_string(),
        (_, Some(picture)) => match now.get("next_change").and_then(Value::as_str) {
            Some(next) => format!("now: {picture} (next change {next})"),
            None => format!("now: {picture}"),
        },
        _ => "now: the running cmux does not report its picture".to_string(),
    };
    println!("{line}");
    println!("file: {}", file.display());
    0
}
