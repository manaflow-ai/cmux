//! Writes the SDK's table (`$OUT_DIR/api.rs`) from the runtime's own sources, the ones the
//! TypeScript package imports: the event streams (`schema/v2/events.json`), the op scopes
//! (`generated/scopes.json`), the live sources (`generated/signals.json`) and the runtime's
//! version (`js/src/index.ts`), all in `cmux-app-host`. Nothing generated is committed.

use serde_json::Value;
use std::fmt::Write as _;
use std::path::{Path, PathBuf};

type Result<T> = std::result::Result<T, String>;

fn main() -> Result<()> {
    let manifest_dir = std::env::var("CARGO_MANIFEST_DIR").map_err(|e| e.to_string())?;
    let host = Path::new(&manifest_dir).join("../cmux-app-host");
    let events = host.join("schema/v2/events.json");
    let scopes = host.join("generated/scopes.json");
    let signals = host.join("generated/signals.json");
    let runtime = host.join("js/src/index.ts");
    // Package-relative paths so warm targets reused across worktrees/slots stay fresh.
    println!("cargo::rerun-if-changed=build.rs");
    for rel in [
        "../cmux-app-host/schema/v2/events.json",
        "../cmux-app-host/generated/scopes.json",
        "../cmux-app-host/generated/signals.json",
        "../cmux-app-host/js/src/index.ts",
    ] {
        println!("cargo::rerun-if-changed={rel}");
    }
    let out = std::env::var("OUT_DIR").map_err(|e| e.to_string())?;
    let source = api(&json(&events)?, &json(&scopes)?, &json(&signals)?, &text(&runtime)?)?;
    write_if_changed(&PathBuf::from(&out).join("api.rs"), source.as_bytes())?;
    customize_types(Path::new(&manifest_dir), Path::new(&out))
}

fn write_if_changed(path: &Path, content: &[u8]) -> Result<()> {
    if std::fs::read(path).ok().as_deref() == Some(content) {
        return Ok(());
    }
    std::fs::write(path, content).map_err(|e| e.to_string())
}

/// The customize schema's types (`cmux_customize::schema`, the one source `cmux customize
/// schema` prints): the Rust tables into `$OUT_DIR`, and the TypeScript types into the
/// package's `src/generated/customize.ts` (gitignored), which every build of this crate
/// writes, so a checkout's copy is never older than its tables. A tree that cannot be
/// written (a vendored copy) warns; the crate's test then names the stale file.
fn customize_types(manifest_dir: &Path, out: &Path) -> Result<()> {
    let schema = cmux_customize::schema::Schema::current();
    let rust = cmux_customize::schema::rust(&schema);
    let typescript = cmux_customize::schema::typescript(&schema);
    write_if_changed(&out.join("customize.rs"), rust.as_bytes())?;
    write_if_changed(&out.join("customize.ts"), typescript.as_bytes())?;
    let file = manifest_dir.join(TYPESCRIPT_TYPES);
    if std::fs::read_to_string(&file).ok().as_deref() != Some(typescript.as_str()) {
        let written = file
            .parent()
            .map_or(Ok(()), std::fs::create_dir_all)
            .and_then(|()| std::fs::write(&file, &typescript));
        if let Err(error) = written {
            println!("cargo::warning=could not write {}: {error}", file.display());
        }
    }
    Ok(())
}

/// Where the TypeScript types go, relative to this crate (`cmux-extension-sdk/customize`).
const TYPESCRIPT_TYPES: &str = "typescript/src/generated/customize.ts";

fn text(path: &Path) -> Result<String> {
    std::fs::read_to_string(path).map_err(|e| format!("{}: {e}", path.display()))
}

fn json(path: &Path) -> Result<Value> {
    serde_json::from_str(&text(path)?).map_err(|e| format!("{}: {e}", path.display()))
}

fn str_at<'a>(value: &'a Value, key: &str, what: &str) -> Result<&'a str> {
    value.get(key).and_then(Value::as_str).ok_or_else(|| format!("{what}: no string {key}"))
}

fn list_at(value: &Value, key: &str, what: &str) -> Result<String> {
    let items =
        value.get(key).and_then(Value::as_array).ok_or_else(|| format!("{what}: no list {key}"))?;
    let strings = items
        .iter()
        .map(|item| {
            item.as_str()
                .map(|s| format!("{s:?}"))
                .ok_or_else(|| format!("{what}: {key} holds a non-string"))
        })
        .collect::<Result<Vec<_>>>()?;
    Ok(format!("&[{}]", strings.join(", ")))
}

fn api(events: &Value, scopes: &Value, signals: &Value, runtime: &str) -> Result<String> {
    let api_version = str_at(scopes, "apiVersion", "scopes.json")?;
    let runtime_version = runtime
        .lines()
        .find_map(|line| line.strip_prefix("export const RUNTIME_VERSION = \""))
        .and_then(|rest| rest.strip_suffix('"'))
        .ok_or("js/src/index.ts: no RUNTIME_VERSION")?;
    let ops = scopes.get("ops").ok_or("scopes.json: no ops")?;
    let mut out = String::new();
    let w = |e: std::fmt::Error| e.to_string();
    writeln!(out, "/// The app API this crate describes (`cmux app API` in cmux-app.d.ts).")
        .map_err(w)?;
    writeln!(out, "pub const API_VERSION: &str = {api_version:?};").map_err(w)?;
    writeln!(out, "/// The extension runtime this crate was built against.").map_err(w)?;
    writeln!(out, "pub const RUNTIME_VERSION: &str = {runtime_version:?};").map_err(w)?;
    writeln!(out, "/// Every event stream an extension can subscribe to.").map_err(w)?;
    writeln!(out, "pub const EVENTS: &[Event] = &[").map_err(w)?;
    // serde_json's map is sorted, so the table is in name order like the TypeScript one.
    for (name, event) in
        events.get("events").and_then(Value::as_object).ok_or("events.json: no events")?
    {
        let reads = str_at(event, "reads", name)?;
        let scope = ops.get(reads).map(|op| str_at(op, "scope", reads)).transpose()?;
        let scope = scope
            .ok_or_else(|| format!("events.json: {name} reads {reads}, which apps cannot call"))?;
        // A reads op with a placeholder scope (`integration:<provider>`): the stream names its own.
        let scope = event.get("scope").and_then(Value::as_str).unwrap_or(scope);
        let docs = str_at(event, "docs", name)?;
        writeln!(
            out,
            "    Event {{ name: {name:?}, docs: {docs:?}, reads: {reads:?}, scope: {scope:?} }},"
        )
        .map_err(w)?;
    }
    writeln!(out, "];").map_err(w)?;
    writeln!(out, "/// Every live source `cmux.watch` reads.").map_err(w)?;
    writeln!(out, "pub const SIGNALS: &[Signal] = &[").map_err(w)?;
    for (name, signal) in
        signals.get("signals").and_then(Value::as_object).ok_or("signals.json: no signals")?
    {
        let docs = str_at(signal, "docs", name)?;
        let scopes = list_at(signal, "scopes", name)?;
        let push = list_at(signal, "push", name)?;
        writeln!(
            out,
            "    Signal {{ name: {name:?}, docs: {docs:?}, scopes: {scopes}, push: {push} }},"
        )
        .map_err(w)?;
    }
    writeln!(out, "];").map_err(w)?;
    Ok(out)
}
