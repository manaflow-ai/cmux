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
    let events_obj =
        events.get("events").and_then(Value::as_object).ok_or("events.json: no events")?;
    for (name, event) in events_obj {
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
    let event_names: Vec<&str> = events_obj.keys().map(String::as_str).collect();
    write_lookup_fn(&mut out, "find_event", "EVENTS", "Event", &event_names)?;
    writeln!(out, "/// Every live source `cmux.watch` reads.").map_err(w)?;
    writeln!(out, "pub const SIGNALS: &[Signal] = &[").map_err(w)?;
    let signals_obj =
        signals.get("signals").and_then(Value::as_object).ok_or("signals.json: no signals")?;
    for (name, signal) in signals_obj {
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
    let signal_names: Vec<&str> = signals_obj.keys().map(String::as_str).collect();
    write_lookup_fn(&mut out, "find_signal", "SIGNALS", "Signal", &signal_names)?;
    Ok(out)
}

fn write_lookup_fn(
    out: &mut String,
    fn_name: &str,
    table_name: &str,
    ret_ty: &str,
    names: &[&str],
) -> Result<()> {
    let w = |e: std::fmt::Error| e.to_string();
    // Pick smallest power-of-two table >= 2 * names.len() with a collision-free hash
    // over (len, first_byte, mid_byte, last_byte) using pure usize arithmetic (zero casts).
    let cap = (names.len().saturating_mul(2)).max(16).next_power_of_two();
    let mask = cap - 1;
    let mut found: Option<(usize, usize, usize, u32, Vec<u8>)> = None;
    'search: for m1 in [1usize, 3, 5, 7, 11, 13, 17, 19, 23, 29, 31, 37, 41, 43, 47, 53] {
        for m2 in [1usize, 3, 5, 7, 11, 13, 17, 19, 23, 29, 31, 37, 41, 43, 47, 53] {
            for m3 in [0usize, 1, 3, 5, 7, 11, 13, 17, 19, 23, 29, 31] {
                for shift in 0u32..8 {
                    let mut slots = vec![u8::MAX; cap];
                    let mut ok = true;
                    for (idx, &name) in names.iter().enumerate() {
                        let b = name.as_bytes();
                        if b.is_empty() || idx >= usize::from(u8::MAX) {
                            ok = false;
                            break;
                        }
                        let h = b
                            .len()
                            .wrapping_mul(m1)
                            .wrapping_add(usize::from(b[0]).wrapping_mul(m2))
                            .wrapping_add(usize::from(b[b.len() >> 1]).wrapping_mul(m3))
                            .wrapping_add(usize::from(b[b.len() - 1]));
                        let slot = (h >> shift) & mask;
                        if slots[slot] != u8::MAX {
                            ok = false;
                            break;
                        }
                        slots[slot] = idx as u8;
                    }
                    if ok {
                        found = Some((m1, m2, m3, shift, slots));
                        break 'search;
                    }
                }
            }
        }
    }
    let (m1, m2, m3, shift, slots) =
        found.ok_or_else(|| format!("no perfect hash found for {table_name}"))?;
    let lut_name = format!("{table_name}_PHF");
    write!(out, "const {lut_name}: [u8; {cap}] = [").map_err(w)?;
    for (i, s) in slots.iter().enumerate() {
        if i > 0 {
            out.push_str(", ");
        }
        write!(out, "{s}").map_err(w)?;
    }
    writeln!(out, "];").map_err(w)?;
    writeln!(out, "#[inline]").map_err(w)?;
    writeln!(out, "pub(crate) fn {fn_name}(name: &str) -> Option<&'static {ret_ty}> {{")
        .map_err(w)?;
    writeln!(out, "    let b = name.as_bytes();").map_err(w)?;
    writeln!(out, "    let first = *b.first()?;").map_err(w)?;
    writeln!(out, "    let last = *b.last()?;").map_err(w)?;
    if m3 != 0 {
        writeln!(out, "    let mid = *b.get(b.len() >> 1)?;").map_err(w)?;
    }
    let len_term =
        if m1 == 1 { "b.len()".to_owned() } else { format!("b.len().wrapping_mul({m1}usize)") };
    let first_term = if m2 == 1 {
        "usize::from(first)".to_owned()
    } else {
        format!("usize::from(first).wrapping_mul({m2}usize)")
    };
    writeln!(out, "    let h = {len_term}").map_err(w)?;
    writeln!(out, "        .wrapping_add({first_term})").map_err(w)?;
    if m3 == 1 {
        writeln!(out, "        .wrapping_add(usize::from(mid))").map_err(w)?;
    } else if m3 != 0 {
        writeln!(out, "        .wrapping_add(usize::from(mid).wrapping_mul({m3}usize))")
            .map_err(w)?;
    }
    writeln!(out, "        .wrapping_add(usize::from(last));").map_err(w)?;
    if shift == 0 {
        writeln!(out, "    let slot = h & {mask}usize;").map_err(w)?;
    } else {
        writeln!(out, "    let slot = (h >> {shift}u32) & {mask}usize;").map_err(w)?;
    }
    writeln!(out, "    let idx = usize::from(*{lut_name}.get(slot)?);").map_err(w)?;
    writeln!(out, "    let entry = {table_name}.get(idx)?;").map_err(w)?;
    writeln!(out, "    (entry.name == name).then_some(entry)").map_err(w)?;
    writeln!(out, "}}").map_err(w)?;
    Ok(())
}
