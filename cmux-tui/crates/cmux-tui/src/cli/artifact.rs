//! `cmux artifact create|update|list|show|export|open|delete`: manage durable, versioned,
//! session-scoped artifacts persisted in `acpmux`'s artifact store (`<ACPMUX_HOME>/artifacts`).
//!
//! Artifacts created from `/tmp` or scratch files are copied into content-addressed storage along
//! with any referenced local images/assets so they survive restarts and `/tmp` cleanup.

use std::io::Write as _;
use std::path::{Path, PathBuf};

use acpmux::artifact_store::{
    ArtifactKind, ArtifactStore, CreateArtifactInput, ListArtifactsFilter, UpdateArtifactInput,
};
use base64::{Engine as _, engine::general_purpose::STANDARD as BASE64};
use cmux_action_catalog::deep_link::artifact_web_link;
use serde_json::json;

use super::{GlobalArgs, OutputMode};

pub(super) const USAGE: &str = "\
usage: cmux artifact <verb> [options]

Manage durable, versioned, session-scoped artifacts stored in acpmux.

Verbs:
  create   [--file <path> | --content <text>] [--title <title>] [--kind <kind>]
           [--session <id>] [--workspace <id>] [--id <id>] [--pin] [--note <text>]
  update   <id> [--file <path> | --content <text>] [--title <title>] [--kind <kind>]
           [--pin | --unpin] [--note <text>]
  list     [--session <id>] [--workspace <id>] [--kind <kind>] [--pinned]
           [--query <text>] [--limit <n>]
  show     <id> [--version <n>] [--meta]
  export   <id> --out <path> [--version <n>]
  open     <id> [--version <n>]
  delete   <id>

Kinds: markdown, html, react, svg, mermaid, image, pdf, code, json.
Common options: --store-dir <dir>, --json.
";

#[derive(Debug, PartialEq, Eq)]
pub(super) enum Action {
    Create { input: CreateArtifactInput, store_dir: Option<PathBuf> },
    Update { input: UpdateArtifactInput, store_dir: Option<PathBuf> },
    List { filter: ListArtifactsFilter, store_dir: Option<PathBuf> },
    Show { id: String, version: Option<u32>, meta_only: bool, store_dir: Option<PathBuf> },
    Export { id: String, out: PathBuf, version: Option<u32>, store_dir: Option<PathBuf> },
    Open { id: String, version: Option<u32>, store_dir: Option<PathBuf> },
    Delete { id: String, store_dir: Option<PathBuf> },
}

pub(super) fn run_if_requested(args: &[String]) -> Option<i32> {
    let (global, words) = super::parse_globals(args).ok()?;
    let (scope, rest) = words.split_first()?;
    if scope != "artifact" {
        return None;
    }
    let asks_help = rest.iter().any(|word| matches!(word.as_str(), "-h" | "--help"));
    let Some((verb, after)) = rest.split_first().filter(|(v, _)| *v != "help" && !asks_help) else {
        print!("{USAGE}");
        return Some(0);
    };
    let cwd = std::env::current_dir().unwrap_or_else(|_| PathBuf::from("."));
    let action = match parse_action(verb, after, &cwd) {
        Ok(action) => action,
        Err(message) => return Some(failure(&global, "usage.invalid", &message, 2)),
    };
    Some(execute(&global, action))
}

pub(super) fn parse_action(verb: &str, args: &[String], cwd: &Path) -> Result<Action, String> {
    match verb {
        "create" => parse_create(args, cwd),
        "update" => parse_update(args, cwd),
        "list" | "ls" => parse_list(args, cwd),
        "show" | "get" => parse_show(args, cwd),
        "export" => parse_export(args, cwd),
        "open" => parse_open(args, cwd),
        "delete" | "rm" => parse_delete(args, cwd),
        other => Err(format!("unknown artifact verb `{other}`; run `cmux artifact --help`")),
    }
}

fn resolve_path(raw: &str, cwd: &Path) -> PathBuf {
    let p = PathBuf::from(raw);
    if p.is_absolute() { p } else { cwd.join(p) }
}

fn default_session_id() -> String {
    std::env::var("ACPMUX_SESSION_ID")
        .or_else(|_| std::env::var("CMUX_SESSION_ID"))
        .ok()
        .filter(|s| !s.trim().is_empty())
        .unwrap_or_else(|| "default".to_owned())
}

fn next_flag_value(
    flag: &str,
    inline: Option<String>,
    args: &[String],
    index: &mut usize,
) -> Result<String, String> {
    if let Some(value) = inline {
        return Ok(value);
    }
    let val = args.get(*index).cloned().ok_or_else(|| format!("{flag} requires a value"))?;
    *index += 1;
    Ok(val)
}

fn split_flag(arg: &str) -> (&str, Option<String>) {
    match arg.split_once('=') {
        Some((flag, value)) => (flag, Some(value.to_owned())),
        None => (arg, None),
    }
}

fn parse_kind_flag(raw: &str) -> Result<ArtifactKind, String> {
    ArtifactKind::parse(raw).ok_or_else(|| format!("unsupported artifact kind `{raw}`"))
}

fn parse_create(args: &[String], cwd: &Path) -> Result<Action, String> {
    let mut input = CreateArtifactInput { session_id: default_session_id(), ..Default::default() };
    let mut store_dir = None;
    let mut i = 0;
    while let Some(arg) = args.get(i) {
        i += 1;
        if !arg.starts_with("--") {
            if input.source_path.is_none() {
                input.source_path = Some(resolve_path(arg, cwd));
                continue;
            }
            return Err(format!("unexpected argument `{arg}`"));
        }
        let (flag, inline) = split_flag(arg);
        match flag {
            "--file" => {
                let raw = next_flag_value(flag, inline, args, &mut i)?;
                input.source_path = Some(resolve_path(&raw, cwd));
            }
            "--content" => {
                let raw = next_flag_value(flag, inline, args, &mut i)?;
                input.content = Some(raw.into_bytes());
            }
            "--title" => input.title = Some(next_flag_value(flag, inline, args, &mut i)?),
            "--kind" => {
                let raw = next_flag_value(flag, inline, args, &mut i)?;
                input.kind = Some(parse_kind_flag(&raw)?);
            }
            "--mime" => input.mime_type = Some(next_flag_value(flag, inline, args, &mut i)?),
            "--session" => input.session_id = next_flag_value(flag, inline, args, &mut i)?,
            "--workspace" => {
                input.workspace_id = Some(next_flag_value(flag, inline, args, &mut i)?);
            }
            "--id" => input.id = Some(next_flag_value(flag, inline, args, &mut i)?),
            "--note" => input.note = Some(next_flag_value(flag, inline, args, &mut i)?),
            "--pin" => input.pinned = true,
            "--store-dir" => {
                let raw = next_flag_value(flag, inline, args, &mut i)?;
                store_dir = Some(resolve_path(&raw, cwd));
            }
            other => return Err(format!("unknown option `{other}` for `cmux artifact create`")),
        }
    }
    if input.source_path.is_none() && input.content.is_none() {
        return Err("create requires --file <path> or --content <text>".into());
    }
    Ok(Action::Create { input, store_dir })
}

fn parse_update(args: &[String], cwd: &Path) -> Result<Action, String> {
    let mut id: Option<String> = None;
    let mut input = UpdateArtifactInput::default();
    let mut store_dir = None;
    let mut i = 0;
    while let Some(arg) = args.get(i) {
        i += 1;
        if !arg.starts_with("--") {
            if id.is_none() {
                id = Some(arg.clone());
                continue;
            }
            return Err(format!("unexpected argument `{arg}`"));
        }
        let (flag, inline) = split_flag(arg);
        match flag {
            "--file" => {
                let raw = next_flag_value(flag, inline, args, &mut i)?;
                input.source_path = Some(resolve_path(&raw, cwd));
            }
            "--content" => {
                let raw = next_flag_value(flag, inline, args, &mut i)?;
                input.content = Some(raw.into_bytes());
            }
            "--title" => input.title = Some(next_flag_value(flag, inline, args, &mut i)?),
            "--kind" => {
                let raw = next_flag_value(flag, inline, args, &mut i)?;
                input.kind = Some(parse_kind_flag(&raw)?);
            }
            "--mime" => input.mime_type = Some(next_flag_value(flag, inline, args, &mut i)?),
            "--note" => input.note = Some(next_flag_value(flag, inline, args, &mut i)?),
            "--pin" => input.pinned = Some(true),
            "--unpin" => input.pinned = Some(false),
            "--store-dir" => {
                let raw = next_flag_value(flag, inline, args, &mut i)?;
                store_dir = Some(resolve_path(&raw, cwd));
            }
            other => return Err(format!("unknown option `{other}` for `cmux artifact update`")),
        }
    }
    input.id = id.ok_or_else(|| "update requires an artifact <id>".to_owned())?;
    Ok(Action::Update { input, store_dir })
}

fn parse_list(args: &[String], cwd: &Path) -> Result<Action, String> {
    let mut filter = ListArtifactsFilter::default();
    let mut store_dir = None;
    let mut i = 0;
    while let Some(arg) = args.get(i) {
        i += 1;
        if !arg.starts_with("--") {
            return Err(format!("unexpected argument `{arg}`"));
        }
        let (flag, inline) = split_flag(arg);
        match flag {
            "--session" => filter.session_id = Some(next_flag_value(flag, inline, args, &mut i)?),
            "--workspace" => {
                filter.workspace_id = Some(next_flag_value(flag, inline, args, &mut i)?);
            }
            "--kind" => {
                let raw = next_flag_value(flag, inline, args, &mut i)?;
                filter.kind = Some(parse_kind_flag(&raw)?);
            }
            "--pinned" => filter.pinned = Some(true),
            "--query" => filter.query = Some(next_flag_value(flag, inline, args, &mut i)?),
            "--limit" => {
                let raw = next_flag_value(flag, inline, args, &mut i)?;
                let parsed = raw
                    .parse::<usize>()
                    .map_err(|_| format!("--limit must be a positive integer, got `{raw}`"))?;
                filter.limit = Some(parsed);
            }
            "--store-dir" => {
                let raw = next_flag_value(flag, inline, args, &mut i)?;
                store_dir = Some(resolve_path(&raw, cwd));
            }
            other => return Err(format!("unknown option `{other}` for `cmux artifact list`")),
        }
    }
    Ok(Action::List { filter, store_dir })
}

fn parse_version(raw: &str) -> Result<u32, String> {
    let trimmed = raw.trim().trim_start_matches('v');
    trimmed
        .parse::<u32>()
        .ok()
        .filter(|v| *v > 0)
        .ok_or_else(|| format!("--version must be a positive integer, got `{raw}`"))
}

fn parse_show(args: &[String], cwd: &Path) -> Result<Action, String> {
    let mut id = None;
    let mut version = None;
    let mut meta_only = false;
    let mut store_dir = None;
    let mut i = 0;
    while let Some(arg) = args.get(i) {
        i += 1;
        if !arg.starts_with("--") {
            if id.is_none() {
                id = Some(arg.clone());
                continue;
            }
            return Err(format!("unexpected argument `{arg}`"));
        }
        let (flag, inline) = split_flag(arg);
        match flag {
            "--version" => {
                let raw = next_flag_value(flag, inline, args, &mut i)?;
                version = Some(parse_version(&raw)?);
            }
            "--meta" => meta_only = true,
            "--store-dir" => {
                let raw = next_flag_value(flag, inline, args, &mut i)?;
                store_dir = Some(resolve_path(&raw, cwd));
            }
            other => return Err(format!("unknown option `{other}` for `cmux artifact show`")),
        }
    }
    let id = id.ok_or_else(|| "show requires an artifact <id>".to_owned())?;
    Ok(Action::Show { id, version, meta_only, store_dir })
}

fn parse_export(args: &[String], cwd: &Path) -> Result<Action, String> {
    let mut id = None;
    let mut out = None;
    let mut version = None;
    let mut store_dir = None;
    let mut i = 0;
    while let Some(arg) = args.get(i) {
        i += 1;
        if !arg.starts_with("--") {
            if id.is_none() {
                id = Some(arg.clone());
                continue;
            }
            return Err(format!("unexpected argument `{arg}`"));
        }
        let (flag, inline) = split_flag(arg);
        match flag {
            "--out" => {
                let raw = next_flag_value(flag, inline, args, &mut i)?;
                out = Some(resolve_path(&raw, cwd));
            }
            "--version" => {
                let raw = next_flag_value(flag, inline, args, &mut i)?;
                version = Some(parse_version(&raw)?);
            }
            "--store-dir" => {
                let raw = next_flag_value(flag, inline, args, &mut i)?;
                store_dir = Some(resolve_path(&raw, cwd));
            }
            other => return Err(format!("unknown option `{other}` for `cmux artifact export`")),
        }
    }
    let id = id.ok_or_else(|| "export requires an artifact <id>".to_owned())?;
    let out = out.ok_or_else(|| "export requires --out <path>".to_owned())?;
    Ok(Action::Export { id, out, version, store_dir })
}

fn parse_open(args: &[String], cwd: &Path) -> Result<Action, String> {
    let mut id = None;
    let mut version = None;
    let mut store_dir = None;
    let mut i = 0;
    while let Some(arg) = args.get(i) {
        i += 1;
        if !arg.starts_with("--") {
            if id.is_none() {
                id = Some(arg.clone());
                continue;
            }
            return Err(format!("unexpected argument `{arg}`"));
        }
        let (flag, inline) = split_flag(arg);
        match flag {
            "--version" => {
                let raw = next_flag_value(flag, inline, args, &mut i)?;
                version = Some(parse_version(&raw)?);
            }
            "--store-dir" => {
                let raw = next_flag_value(flag, inline, args, &mut i)?;
                store_dir = Some(resolve_path(&raw, cwd));
            }
            other => return Err(format!("unknown option `{other}` for `cmux artifact open`")),
        }
    }
    let id = id.ok_or_else(|| "open requires an artifact <id>".to_owned())?;
    Ok(Action::Open { id, version, store_dir })
}

fn parse_delete(args: &[String], cwd: &Path) -> Result<Action, String> {
    let mut id = None;
    let mut store_dir = None;
    let mut i = 0;
    while let Some(arg) = args.get(i) {
        i += 1;
        if !arg.starts_with("--") {
            if id.is_none() {
                id = Some(arg.clone());
                continue;
            }
            return Err(format!("unexpected argument `{arg}`"));
        }
        let (flag, inline) = split_flag(arg);
        match flag {
            "--store-dir" => {
                let raw = next_flag_value(flag, inline, args, &mut i)?;
                store_dir = Some(resolve_path(&raw, cwd));
            }
            other => return Err(format!("unknown option `{other}` for `cmux artifact delete`")),
        }
    }
    let id = id.ok_or_else(|| "delete requires an artifact <id>".to_owned())?;
    Ok(Action::Delete { id, store_dir })
}

fn open_store(store_dir: Option<&Path>) -> anyhow::Result<(ArtifactStore, PathBuf)> {
    let root = match store_dir {
        Some(dir) => dir.to_path_buf(),
        None => acpmux::config::home().join("artifacts"),
    };
    let store = ArtifactStore::open(&root)?;
    Ok((store, root))
}

fn print_json(value: &serde_json::Value) {
    if let Ok(text) = serde_json::to_string_pretty(value) {
        println!("{text}");
    }
}

fn execute(global: &GlobalArgs, action: Action) -> i32 {
    let store_dir = match &action {
        Action::Create { store_dir, .. }
        | Action::Update { store_dir, .. }
        | Action::List { store_dir, .. }
        | Action::Show { store_dir, .. }
        | Action::Export { store_dir, .. }
        | Action::Open { store_dir, .. }
        | Action::Delete { store_dir, .. } => store_dir.as_deref(),
    };
    let (store, root) = match open_store(store_dir) {
        Ok(pair) => pair,
        Err(err) => return failure(global, "artifact.store_error", &format!("{err:#}"), 1),
    };

    match action {
        Action::Create { input, .. } => match store.create(input) {
            Ok(record) => {
                if matches!(global.output, OutputMode::Json) {
                    print_json(
                        &json!({ "ok": true, "artifact": record, "link": artifact_web_link(&record.id) }),
                    );
                } else {
                    println!(
                        "{}  v{}  {}  {} ({} bytes)",
                        record.id,
                        record.version,
                        record.kind.as_str(),
                        record.title,
                        record.size_bytes
                    );
                    print_link(&record.id);
                }
                0
            }
            Err(err) => failure(global, "artifact.create_failed", &format!("{err:#}"), 1),
        },
        Action::Update { input, .. } => match store.update(input) {
            Ok(record) => {
                if matches!(global.output, OutputMode::Json) {
                    print_json(
                        &json!({ "ok": true, "artifact": record, "link": artifact_web_link(&record.id) }),
                    );
                } else {
                    println!(
                        "{}  v{}  {}  {} ({} bytes)",
                        record.id,
                        record.version,
                        record.kind.as_str(),
                        record.title,
                        record.size_bytes
                    );
                    print_link(&record.id);
                }
                0
            }
            Err(err) => failure(global, "artifact.update_failed", &format!("{err:#}"), 1),
        },
        Action::List { filter, .. } => match store.list(&filter) {
            Ok(items) => {
                if matches!(global.output, OutputMode::Json) {
                    print_json(&json!({ "ok": true, "artifacts": items }));
                } else if items.is_empty() {
                    println!("No artifacts found.");
                } else {
                    for item in items {
                        let pin = if item.pinned { "*" } else { " " };
                        println!(
                            "{pin} {:<20} v{:<3} {:<8} {:<16} {}",
                            item.id,
                            item.version,
                            item.kind.as_str(),
                            item.session_id,
                            item.title
                        );
                    }
                }
                0
            }
            Err(err) => failure(global, "artifact.list_failed", &format!("{err:#}"), 1),
        },
        Action::Show { id, version, meta_only, .. } => match store.get(&id, version) {
            Ok(content) => {
                if matches!(global.output, OutputMode::Json) {
                    let mut out = json!({
                        "ok": true,
                        "artifact": content.record,
                        "version": content.version,
                        "sha256": content.sha256,
                        "mimeType": content.mime_type,
                        "sizeBytes": content.bytes.len(),
                        "assets": content.assets,
                        "storagePath": content.storage_path.map(|p| p.display().to_string()),
                    });
                    if !meta_only {
                        if let Some(text) = content.text {
                            out["content"] = serde_json::Value::String(text);
                        } else {
                            out["contentBase64"] =
                                serde_json::Value::String(BASE64.encode(&content.bytes));
                        }
                    }
                    print_json(&out);
                } else if meta_only {
                    println!(
                        "id: {}\ntitle: {}\nkind: {}\nversion: v{}\nsession: {}\nsize: {} bytes\nsha256: {}",
                        content.record.id,
                        content.record.title,
                        content.record.kind.as_str(),
                        content.version,
                        content.record.session_id,
                        content.bytes.len(),
                        content.sha256
                    );
                } else if let Some(text) = content.text {
                    let _ = std::io::stdout().write_all(text.as_bytes());
                } else {
                    let _ = std::io::stdout().write_all(&content.bytes);
                }
                0
            }
            Err(err) => failure(global, "artifact.not_found", &format!("{err:#}"), 1),
        },
        Action::Export { id, out, version, .. } => match store.export(&id, &out, version) {
            Ok(result) => {
                if matches!(global.output, OutputMode::Json) {
                    print_json(&json!({ "ok": true, "export": result }));
                } else {
                    println!(
                        "Exported {} v{} -> {}",
                        result.id, result.version, result.output_path
                    );
                }
                0
            }
            Err(err) => failure(global, "artifact.export_failed", &format!("{err:#}"), 1),
        },
        Action::Open { id, version, .. } => {
            if let Err(err) = acpmux::artifact_store::validate_artifact_id(&id) {
                return failure(global, "artifact.open_failed", &format!("{err:#}"), 1);
            }
            // Older CLIs wrote extensionless files at opened/<id>-v<version>.
            // A directory cannot replace that file. Keep prior exports intact.
            let preview_dir = root.join("previews").join(format!(
                "{}-v{}",
                id,
                version.map(|v| v.to_string()).unwrap_or_else(|| "latest".into())
            ));
            // A directory, so the export is `ID-vN.<ext>` (`.md`, `.html`) and opens as its kind;
            // a missing one made it an extensionless file.
            if let Err(err) = std::fs::create_dir_all(&preview_dir) {
                return failure(global, "artifact.open_failed", &format!("{err:#}"), 1);
            }
            match store.export(&id, &preview_dir, version) {
                Ok(result) => {
                    if matches!(global.output, OutputMode::Json) {
                        print_json(&json!({
                            "ok": true,
                            "id": result.id,
                            "version": result.version,
                            "path": result.output_path,
                            "bundledAssets": result.bundled_assets,
                        }));
                    } else {
                        println!("{}", result.output_path);
                    }
                    0
                }
                Err(err) => failure(global, "artifact.open_failed", &format!("{err:#}"), 1),
            }
        }
        Action::Delete { id, .. } => match store.delete(&id) {
            Ok(deleted) => {
                if matches!(global.output, OutputMode::Json) {
                    print_json(&json!({ "ok": true, "id": id, "deleted": deleted }));
                } else if deleted {
                    println!("Deleted artifact {id}");
                } else {
                    println!("Artifact {id} not found");
                }
                0
            }
            Err(err) => failure(global, "artifact.delete_failed", &format!("{err:#}"), 1),
        },
    }
}

/// The link to the artifact: a GitHub PR body or a browser carries it, and cmux opens it.
fn print_link(id: &str) {
    if let Some(link) = artifact_web_link(id) {
        println!("{link}");
    }
}

fn failure(global: &GlobalArgs, code: &str, message: &str, exit: i32) -> i32 {
    let message = match global.output {
        OutputMode::Quiet | OutputMode::Human => format!("cmux artifact: {message}"),
        _ => message.to_owned(),
    };
    super::wire::print_local_error(
        &json!({"code": code, "message": message, "details": {}, "retryable": false}),
        global.output,
        exit,
    )
}

#[cfg(test)]
#[path = "artifact_tests.rs"]
mod tests;
