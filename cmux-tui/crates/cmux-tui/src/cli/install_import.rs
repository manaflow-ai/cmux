//! `cmux import`: bring settings and setup over from another cmux install on
//! this Mac (a DEV build, NIGHTLY, cmux NEXT, RC, the release) or from
//! Ghostty. Reading and planning live in `cmux-install-import`; this command
//! picks the source and this build, prints the dry run, and applies it: the
//! file items after a backup, then the app's steps (workspaces, browser
//! profiles, the Chief's memory) through this binary's own verbs.
//!
//! The app's first-launch offer and its Settings › Import card run the same
//! command with `--json`.

use std::path::{Path, PathBuf};

use cmux_agent_pane_policy::build_identity::BuildIdentity;
use cmux_install_import::plan::{self, Action, Category, Plan, Step};
use cmux_install_import::{apply, ghostty, install, ledger, settings, workspaces};
use serde_json::{Value, json};

use crate::cli::OutputMode;
use crate::cli::cloud_start_chat::{Ran, Runner, SelfRunner};

pub(in crate::cli) const USAGE: &str = "\
usage: cmux import [list] [--all] [--json]
       cmux import --from INSTALL [--only CATEGORY,...] [--json]
       cmux import --from INSTALL --apply [--replace --yes] [--only CATEGORY,...] [--json]
       cmux import --from ghostty [--apply [--replace --yes]] [--json]
       cmux import offer [--answered] [--json]

Brings settings and setup over from another cmux install on this Mac into
this one (the app this cmux belongs to). Without --apply it is a dry run:
it prints what would be added, what this build already has, and what this
build has with another value. --apply adds what this build lacks and keeps
every differing value; add --replace --yes to replace those too. Every file
a run changes is first copied to a backup folder (printed). The other
install is only read, never written.

INSTALL is an install's key, bundle id, tag or app name, or release,
nightly, next, rc (`cmux import` lists them), or ghostty (Ghostty's config:
font, theme, cursor and opacity onto cmux's settings).

CATEGORY: settings, keybindings, themes, config (cmux.json, commands, views,
skills, ...), harnesses, browser-profiles (names and colors; site data stays
in the other build), workspaces (screens, splits, folders, pages; agent chats
stay), chief-profile, chief-memory (merged, deduplicated, secrets dropped),
automations (come over turned off). Secrets and keys are never copied.

`offer` says whether the app should offer an import at first launch;
`--answered` records that the person answered it.
";

/// `Some(exit code)` when `args` is `import …`.
pub(in crate::cli) fn run_if_requested(args: &[String]) -> Option<i32> {
    let (global, command_args) = crate::cli::parse_globals(args).ok()?;
    let [verb, rest @ ..] = command_args.as_slice() else { return None };
    if verb != "import" {
        return None;
    }
    let mut output = global.output;
    let mut words: Vec<String> = rest.to_vec();
    if let Some(index) = words.iter().position(|word| word == "--json") {
        words.remove(index);
        output = OutputMode::Json;
    }
    if words.iter().any(|word| word == "-h" || word == "--help" || word == "help") {
        print!("{USAGE}");
        return Some(0);
    }
    let parsed = match parse(&words) {
        Ok(parsed) => parsed,
        Err(message) => {
            return Some(crate::cli::app::failure(
                "usage.invalid",
                &format!("cmux: {message}\n{USAGE}"),
                output,
                2,
            ));
        }
    };
    let env = |key: &str| std::env::var(key).ok().filter(|value| !value.trim().is_empty());
    let Some(user_home) = env("HOME").map(PathBuf::from) else {
        return Some(crate::cli::app::failure("import.failed", "cmux: HOME is not set", output, 1));
    };
    let context = Context {
        env: install::Env::new(&user_home),
        this: this_build(&parsed),
        xdg_config_home: env("XDG_CONFIG_HOME").map(PathBuf::from),
    };
    let mut runner = SelfRunner::new(&global);
    Some(match execute(&context, &parsed, output, &mut runner) {
        Ok(code) => code,
        Err(message) => {
            crate::cli::app::failure("import.failed", &format!("cmux: {message}"), output, 1)
        }
    })
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(super) struct Command {
    pub verb: Verb,
    pub from: Option<String>,
    pub only: Vec<Category>,
    pub apply: bool,
    pub replace: bool,
    pub all: bool,
    pub answered: bool,
    /// This build's bundle id (tests, and a CLI outside any app).
    pub to: Option<String>,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(super) enum Verb {
    #[default]
    List,
    Plan,
    Offer,
}

pub(super) fn parse(words: &[String]) -> Result<Command, String> {
    let mut command = Command::default();
    let mut yes = false;
    let mut it = words.iter();
    let mut positional = Vec::new();
    while let Some(word) = it.next() {
        let mut value = |flag: &str| it.next().cloned().ok_or(format!("{flag} needs a value"));
        match word.as_str() {
            "--from" => command.from = Some(value("--from")?),
            "--to" => command.to = Some(value("--to")?),
            "--only" => {
                for id in value("--only")?.split(',').filter(|id| !id.trim().is_empty()) {
                    let category = Category::from_id(id).ok_or(format!("unknown category {id}"))?;
                    if !command.only.contains(&category) {
                        command.only.push(category);
                    }
                }
            }
            "--apply" => command.apply = true,
            "--dry-run" => {}
            "--replace" => command.replace = true,
            "--yes" | "-y" => yes = true,
            "--all" => command.all = true,
            "--answered" => command.answered = true,
            flag if flag.starts_with('-') => return Err(format!("unknown option {flag}")),
            _ => positional.push(word.as_str()),
        }
    }
    command.verb = match (positional.as_slice(), command.from.is_some()) {
        ([], false) | (["list"], false) => Verb::List,
        ([], true) => Verb::Plan,
        (["offer"], false) => Verb::Offer,
        (_, true) => return Err("--from takes no other words".into()),
        ([other, ..], false) => return Err(format!("unexpected {other}")),
    };
    if command.replace && !command.apply {
        return Err("--replace goes with --apply".into());
    }
    if command.replace && !yes {
        return Err(
            "--replace overwrites what this build has: confirm with --yes (a backup is kept)"
                .into(),
        );
    }
    if command.verb != Verb::Plan && (command.apply || !command.only.is_empty()) {
        return Err("--apply and --only go with --from".into());
    }
    Ok(command)
}

pub(super) struct Context {
    pub env: install::Env,
    pub this: Option<BuildIdentity>,
    pub xdg_config_home: Option<PathBuf>,
}

/// The build this CLI belongs to: `--to`, else the app around it.
fn this_build(command: &Command) -> Option<BuildIdentity> {
    if let Some(bundle_id) = &command.to {
        return Some(BuildIdentity::new(Some(bundle_id), None));
    }
    let exe = std::env::current_exe().ok();
    crate::app_identity::AppIdentity::detect(|key| std::env::var(key).ok(), exe.as_deref())
        .filter(|identity| identity.bundle_id.is_some())
        .map(|identity| identity.build())
}

fn now_ms() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|since| u64::try_from(since.as_millis()).unwrap_or(u64::MAX))
        .unwrap_or(0)
}

pub(super) fn execute(
    context: &Context,
    command: &Command,
    output: OutputMode,
    runner: &mut dyn Runner,
) -> Result<i32, String> {
    let installs = install::detect(&context.env, context.this.as_ref());
    match command.verb {
        Verb::List => Ok(list(&installs, command.all, output)),
        Verb::Offer => offer(context, &installs, command.answered, output),
        Verb::Plan => {
            let this = installs
                .iter()
                .find(|install| install.this)
                .ok_or("this cmux is not inside a cmux app: run the app's own cmux, or pass --to BUNDLE_ID")?;
            let from = command.from.as_deref().unwrap_or_default();
            if from.eq_ignore_ascii_case("ghostty") {
                return import_ghostty(context, this, command, output);
            }
            let source = pick(&installs, from)?;
            if source.key == this.key {
                return Err(format!("{} is this build", source.name));
            }
            let ledger = ledger::load(&this.places.import_dir)?;
            let plan =
                plan::plan(source, this, &ledger.done_workspaces(&source.key)).only(&command.only);
            if !command.apply {
                print_plan(&plan, output);
                return Ok(0);
            }
            apply_plan(this, source, &plan, command.replace, ledger, output, runner)
        }
    }
}

fn pick<'a>(
    installs: &'a [install::Install],
    selector: &str,
) -> Result<&'a install::Install, String> {
    let found: Vec<&install::Install> =
        installs.iter().filter(|install| install.matches(selector)).collect();
    match found.as_slice() {
        [one] => Ok(one),
        [] => Err(format!("no cmux install named {selector} (cmux import lists them)")),
        many => Err(format!(
            "{selector} names {} installs: {}",
            many.len(),
            many.iter().map(|install| install.key.as_str()).collect::<Vec<_>>().join(", ")
        )),
    }
}

/// How many installs `list` shows without `--all`.
const LISTED: usize = 12;

fn list(installs: &[install::Install], all: bool, output: OutputMode) -> i32 {
    let shown: Vec<&install::Install> = installs
        .iter()
        .filter(|install| !install.this)
        .take(if all { usize::MAX } else { LISTED })
        .collect();
    let hidden = installs.iter().filter(|install| !install.this).count() - shown.len();
    if output == OutputMode::Json {
        let this = installs.iter().find(|install| install.this);
        println!("{}", json!({"this": this, "installs": shown, "more": hidden}));
        return 0;
    }
    if let Some(this) = installs.iter().find(|install| install.this) {
        println!("this build: {} ({})", this.name, this.key);
    }
    if shown.is_empty() {
        println!("no other cmux install with settings to import");
        return 0;
    }
    println!("other installs (cmux import --from KEY for a dry run):");
    for install in shown {
        let has: Vec<&str> = install.has.iter().map(|category| category.id()).collect();
        println!("  {:<44} {:<24} {}", install.key, install.name, has.join(", "));
    }
    if hidden > 0 {
        println!("  … {hidden} more (--all)");
    }
    0
}

/// Whether the app's first launch offers an import: the person has not
/// answered the offer yet, and another install has something this build
/// does not share with it.
fn offer(
    context: &Context,
    installs: &[install::Install],
    answered: bool,
    output: OutputMode,
) -> Result<i32, String> {
    let this =
        installs.iter().find(|install| install.this).ok_or("this cmux is not inside a cmux app")?;
    let mut saved = ledger::load(&this.places.import_dir)?;
    if answered {
        saved.offer_answered = true;
        ledger::save(&this.places.import_dir, &saved)?;
    }
    let candidates: Vec<Value> = installs
        .iter()
        .filter(|install| !install.this)
        .filter_map(|install| {
            let plan = plan::plan(install, this, &saved.done_workspaces(&install.key));
            plan.has_changes(false).then(|| {
                json!({"key": install.key, "name": install.name, "kind": install.kind, "summary": plan.summary})
            })
        })
        .take(LISTED)
        .collect();
    let ghostty =
        !ghostty::sources(&context.env.user_home, context.xdg_config_home.as_deref()).is_empty();
    let show = !saved.offer_answered && (!candidates.is_empty() || ghostty);
    if output == OutputMode::Json {
        println!(
            "{}",
            json!({"offer": show, "answered": saved.offer_answered, "sources": candidates, "ghostty": ghostty})
        );
    } else if show {
        println!(
            "offer an import from: {}",
            candidates.iter().filter_map(|c| c["name"].as_str()).collect::<Vec<_>>().join(", ")
        );
    } else {
        println!("no offer");
    }
    Ok(0)
}

fn print_plan(plan: &Plan, output: OutputMode) {
    if output == OutputMode::Json {
        println!("{}", json!({"dry_run": true, "plan": plan}));
        return;
    }
    println!(
        "import from {} ({}) into {} — dry run, nothing written",
        plan.source.name, plan.source.key, plan.target.name
    );
    for count in &plan.summary {
        let Some(category) = count.category else { continue };
        let mut parts = Vec::new();
        if count.add > 0 {
            parts.push(format!("{} to add", count.add));
        }
        if count.steps > 0 {
            parts.push(format!("{} to make", count.steps));
        }
        if count.differs > 0 {
            parts.push(format!("{} differ (kept unless --replace)", count.differs));
        }
        if count.same > 0 {
            parts.push(format!("{} already the same", count.same));
        }
        if count.shared > 0 {
            parts.push("shared with this build".into());
        }
        println!("  {:<17} {}", category.id(), parts.join(", "));
    }
    for item in &plan.items {
        match item.action {
            Action::Add => println!("    + {}", item.id),
            Action::Differs => println!("    ~ {} (differs)", item.id),
            Action::Merge => {
                for key in &item.added {
                    println!("    + {}: {key}", item.id);
                }
                for key in &item.differing {
                    println!("    ~ {}: {key} (differs)", item.id);
                }
            }
            Action::Skip => {
                println!("    - {}: {}", item.id, item.note.as_deref().unwrap_or("skipped"))
            }
            Action::Same | Action::Shared => {}
        }
    }
    for step in &plan.steps {
        match step {
            Step::Workspace(workspace) => {
                println!("    + workspace {} ({} screens)", workspace.name, workspace.screens.len())
            }
            Step::BrowserProfile { name, .. } => println!("    + browser profile {name}"),
            Step::ChiefMemory { from, .. } => {
                println!("    + Chief memory from {}", from.display())
            }
        }
    }
    if !plan.has_changes(true) {
        println!("  nothing to import");
    } else {
        println!(
            "run again with --apply to import (add --replace --yes to also replace what differs)"
        );
    }
}

fn apply_plan(
    this: &install::Install,
    source: &install::Install,
    plan: &Plan,
    replace: bool,
    mut saved: ledger::Ledger,
    output: OutputMode,
    runner: &mut dyn Runner,
) -> Result<i32, String> {
    let at_ms = now_ms();
    let backups = this.places.import_dir.join("backups").join(format!(
        "{}-from-{}",
        apply::stamp(at_ms),
        source.key
    ));
    let report = apply::apply(plan, apply::Options { replace }, &backups);
    let mut made = Vec::new();
    let mut failed: Vec<(String, String)> = report.failed.clone();
    let record = saved.sources.entry(source.key.clone()).or_default();
    for step in &plan.steps {
        match run_step(step, runner) {
            Ok(Some(made_id)) => {
                if let Step::Workspace(workspace) = step {
                    record.workspaces.insert(workspace.key.clone(), made_id.clone());
                }
                if let Step::BrowserProfile { name, .. } = step {
                    record.browser_profiles.push(name.clone());
                }
                made.push(made_id);
            }
            Ok(None) => {}
            Err(error) => failed.push((step_label(step), error)),
        }
    }
    record.runs.push(ledger::Run {
        at_ms,
        backup: report.backup.clone(),
        written: report.written.len() + made.len(),
    });
    saved.offer_answered = true;
    ledger::save(&this.places.import_dir, &saved)?;
    let code = i32::from(!failed.is_empty());
    if output == OutputMode::Json {
        println!(
            "{}",
            json!({
                "applied": true,
                "replace": replace,
                "written": report.written,
                "made": made,
                "kept": report.kept,
                "failed": failed.iter().map(|(what, why)| json!({"item": what, "error": why})).collect::<Vec<_>>(),
                "backup": report.backup,
            })
        );
    } else {
        let count =
            |n: usize, one: &str, many: &str| format!("{n} {}", if n == 1 { one } else { many });
        let mut done = vec![count(report.written.len(), "file written", "files written")];
        if !made.is_empty() {
            done.push(count(made.len(), "app step done", "app steps done"));
        }
        println!("imported from {} into {}: {}", source.name, this.name, done.join(", "));
        if let Some(backup) = &report.backup {
            println!("  backup of what changed: {}", backup.display());
        }
        for kept in &report.kept {
            println!("  kept this build's value: {kept} (--replace --yes to take the other's)");
        }
        for (what, why) in &failed {
            println!("  failed: {what}: {why}");
        }
    }
    Ok(code)
}

fn step_label(step: &Step) -> String {
    match step {
        Step::Workspace(workspace) => format!("workspace {}", workspace.name),
        Step::BrowserProfile { name, .. } => format!("browser profile {name}"),
        Step::ChiefMemory { .. } => "Chief memory".into(),
    }
}

fn ok_json(ran: Ran, what: &str) -> Result<Value, String> {
    if ran.code != 0 {
        let why = if ran.stderr.trim().is_empty() { ran.stdout.trim() } else { ran.stderr.trim() };
        return Err(format!("{what}: {why}"));
    }
    serde_json::from_str(ran.stdout.trim())
        .or_else(|_| Ok(Value::String(ran.stdout.trim().to_owned())))
}

/// The first id with `prefix` in `value` (a reply's `created` or target).
fn find_id(value: &Value, prefix: &str, not: &[&str]) -> Option<String> {
    match value {
        Value::String(text) if text.starts_with(prefix) && !not.contains(&text.as_str()) => {
            Some(text.clone())
        }
        Value::Array(list) => list.iter().find_map(|item| find_id(item, prefix, not)),
        Value::Object(members) => members.values().find_map(|item| find_id(item, prefix, not)),
        _ => None,
    }
}

fn words(list: &[&str]) -> Vec<String> {
    list.iter().map(|word| (*word).to_owned()).collect()
}

/// Runs one app step through this binary; the id of what it made.
fn run_step(step: &Step, runner: &mut dyn Runner) -> Result<Option<String>, String> {
    match step {
        Step::BrowserProfile { name, color, icon, .. } => {
            let listed = ok_json(
                runner.cmux(&words(&["--json", "browser", "profile", "list"])),
                "browser profile list",
            )?;
            let exists = listed
                .to_string()
                .to_lowercase()
                .contains(&format!("\"name\":{}", json!(name.to_lowercase())));
            if exists {
                return Ok(None);
            }
            let mut args = words(&["--json", "browser", "profile", "create", "--name", name]);
            if let Some(color) = color {
                args.extend(words(&["--color", color]));
            }
            if let Some(icon) = icon {
                args.extend(words(&["--icon", icon]));
            }
            ok_json(runner.cmux(&args), "browser profile create")?;
            Ok(Some(name.clone()))
        }
        Step::ChiefMemory { from, to } => {
            chief_memory(from, to).map(|_| Some("chief-memory".into()))
        }
        Step::Workspace(workspace) => make_workspace(workspace, runner).map(Some),
    }
}

/// Merges the source Chief's memory into this build's through its own tool
/// (`optchat-chief memory import-from chief:<home> write`), which backs the
/// database up first, drops secrets and brings only what is new.
fn chief_memory(from: &Path, to: &Path) -> Result<(), String> {
    let brain = crate::cli::chief::brain_binary()
        .ok_or("optchat-chief is not installed beside this cmux")?;
    let mut command = cmux_process::Command::new(brain);
    command
        .arg("memory")
        .arg("import-from")
        .arg(format!("chief:{}", from.display()))
        .arg("write")
        .arg("--stop-host")
        .arg("--mux-home")
        .arg(to)
        .arg("--json");
    let output = command.output().map_err(|error| error.to_string())?;
    if output.status.success() {
        Ok(())
    } else {
        Err(String::from_utf8_lossy(&output.stderr).trim().to_owned())
    }
}

/// Makes one workspace: created in its first screen's first folder, split as
/// the source was, its other screens added, its pages opened, then named,
/// colored, pinned and put in its group.
fn make_workspace(
    workspace: &workspaces::Workspace,
    runner: &mut dyn Runner,
) -> Result<String, String> {
    let first = workspace.screens.first().ok_or("no screens")?;
    let mut args = words(&["--json", "workspace", "create", "--name", &workspace.name]);
    if let Some(cwd) = &first.cwd {
        args.extend(words(&["--cwd", cwd]));
    }
    let reply = ok_json(runner.cmux(&args), "workspace create")?;
    let id = find_id(&reply, "ws_", &[]).ok_or("workspace create named no workspace")?;
    for (index, screen) in workspace.screens.iter().enumerate() {
        let pane = if index == 0 {
            let shown = ok_json(
                runner.cmux(&words(&["--json", "workspace", &id, "show"])),
                "workspace show",
            )?;
            find_id(&shown, "pane_", &[])
        } else {
            let mut args = words(&["--json", "workspace", &id, "screen", "create"]);
            if let Some(name) = &screen.name {
                args.extend(words(&["--name", name]));
            }
            if let Some(cwd) = &screen.cwd {
                args.extend(words(&["--cwd", cwd]));
            }
            let reply = ok_json(runner.cmux(&args), "screen create")?;
            find_id(&reply, "pane_", &[])
        };
        if let Some(pane) = pane {
            split(&pane, &screen.layout, runner)?;
        }
        for url in &screen.urls {
            ok_json(
                runner.cmux(&words(&["--json", "workspace", &id, "open-url", "--url", url])),
                "open-url",
            )?;
        }
    }
    let mut update = words(&["--json", "workspace", &id, "update"]);
    if let Some(color) = &workspace.color {
        update.extend(words(&["--color", color]));
    }
    if let Some(icon) = &workspace.icon {
        update.extend(words(&["--icon", icon]));
    }
    if update.len() > 4 {
        ok_json(runner.cmux(&update), "workspace update")?;
    }
    if workspace.pinned {
        ok_json(runner.cmux(&words(&["--json", "workspace", &id, "pin"])), "workspace pin")?;
    }
    if let Some(group) = &workspace.group {
        let reply = ok_json(
            runner.cmux(&words(&[
                "--json",
                "workspace",
                "group",
                "create",
                "--name",
                group,
                "--reuse",
            ])),
            "group create",
        )?;
        if let Some(group_id) = find_id(&reply, "grp_", &[]) {
            ok_json(
                runner.cmux(&words(&[
                    "--json",
                    "workspace",
                    "group",
                    &group_id,
                    "add",
                    "--workspace",
                    &id,
                ])),
                "group add",
            )?;
        }
    }
    Ok(id)
}

/// Splits `pane` as `layout` says: `a` stays in `pane`, `b` goes in the new
/// pane, each split in its own folder.
fn split(pane: &str, layout: &Value, runner: &mut dyn Runner) -> Result<(), String> {
    if layout.get("kind").and_then(Value::as_str) != Some("split") {
        return Ok(());
    }
    let (Some(a), Some(b)) = (layout.get("a"), layout.get("b")) else { return Ok(()) };
    let dir = if layout.get("dir").and_then(Value::as_str) == Some("down") {
        "--down"
    } else {
        "--right"
    };
    let ratio = layout.get("ratio").and_then(Value::as_f64).unwrap_or(0.5);
    let mut args =
        words(&["--json", "pane", pane, "split", dir, "--ratio", &format!("{ratio:.3}")]);
    if let Some(cwd) = leaf_cwd(b) {
        args.extend(words(&["--cwd", &cwd]));
    }
    let reply = ok_json(runner.cmux(&args), "pane split")?;
    let new_pane = find_id(&reply, "pane_", &[pane]).ok_or("pane split named no new pane")?;
    split(pane, a, runner)?;
    split(&new_pane, b, runner)
}

fn leaf_cwd(layout: &Value) -> Option<String> {
    match layout.get("kind").and_then(Value::as_str)? {
        "leaf" => layout.get("cwd").and_then(Value::as_str).map(str::to_owned),
        _ => layout.get("a").and_then(leaf_cwd),
    }
}

/// Ghostty's mapped settings into this build's `cmux-next.json`.
fn import_ghostty(
    context: &Context,
    this: &install::Install,
    command: &Command,
    output: OutputMode,
) -> Result<i32, String> {
    let files = ghostty::sources(&context.env.user_home, context.xdg_config_home.as_deref());
    let mapped = ghostty::map(&ghostty::read_lines(&files));
    let target = this.places.config_dir.join(cmux_config::location::NEXT_FILE_NAME);
    let text = match std::fs::read_to_string(&target) {
        Ok(text) => text,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => String::new(),
        Err(error) => return Err(format!("{}: {error}", target.display())),
    };
    let current = if text.trim().is_empty() {
        json!({})
    } else {
        cmux_config::jsonc::parse(&text)
            .map_err(|error| format!("{}: {error:?}", target.display()))?
    };
    let (added, differing) = settings::split_wanted(&ghostty::wanted(&mapped), &current);
    let dotted = |list: &[(Vec<String>, Value)]| {
        list.iter().map(|(path, _)| path.join(".")).collect::<Vec<_>>()
    };
    if !command.apply {
        if output == OutputMode::Json {
            println!(
                "{}",
                json!({"dry_run": true, "files": files, "mapped": mapped, "added": dotted(&added), "differing": dotted(&differing)})
            );
        } else if files.is_empty() {
            println!("no Ghostty config found");
        } else {
            println!(
                "import from Ghostty ({}) — dry run, nothing written",
                files.iter().map(|f| f.display().to_string()).collect::<Vec<_>>().join(", ")
            );
            for item in &mapped {
                let mark = if dotted(&added).contains(&item.setting) {
                    "+"
                } else if dotted(&differing).contains(&item.setting) {
                    "~"
                } else {
                    "="
                };
                println!("    {mark} {} = {} (from {})", item.setting, item.value, item.from);
            }
        }
        return Ok(0);
    }
    let mut members = added.clone();
    if command.replace {
        members.extend(differing.iter().cloned());
    }
    let mut backup = None;
    if !members.is_empty() {
        if target.exists() {
            let copy = this
                .places
                .import_dir
                .join("backups")
                .join(format!("{}-from-ghostty", apply::stamp(now_ms())))
                .join("settings")
                .join(cmux_config::location::NEXT_FILE_NAME);
            apply::write_atomic(&copy, text.as_bytes())?;
            backup = copy.parent().and_then(Path::parent).map(Path::to_path_buf);
        }
        let written = settings::set_members(text, &members)?;
        apply::write_atomic(&target, written.as_bytes())?;
    }
    let kept = if command.replace { Vec::new() } else { dotted(&differing) };
    if output == OutputMode::Json {
        println!(
            "{}",
            json!({"applied": true, "set": dotted(&members), "kept": kept, "backup": backup})
        );
    } else {
        println!("imported {} settings from Ghostty", members.len());
        for key in &kept {
            println!("  kept this build's value: {key} (--replace --yes to take Ghostty's)");
        }
    }
    Ok(0)
}

#[cfg(test)]
#[path = "install_import_tests.rs"]
mod tests;
