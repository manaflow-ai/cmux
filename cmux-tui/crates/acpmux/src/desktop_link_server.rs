//! Part of `desktop_link.rs`: one MCP server entry, by name, in an agent's own JSON or TOML
//! config, through the same editors `link` uses (`desktop_link_write.rs`: never another writer's
//! text lost, the Codex config lock held), for a server other than the guest one. `cmux mcp
//! install` (cmux-tui `cli/mcp_install.rs`) writes `cmux mcp serve` with it.
//!
//! The caller says which entries it may replace or remove (`allowed`): the check runs on the text
//! of every round of the edit, so an entry that appears while the edit waits or races another
//! writer is judged too, and one not allowed is refused with [`is_foreign`].

use std::path::Path;

use anyhow::{Context, Result, bail};
use serde_json::Value;

use super::super::{ForeignEntry, Ordered, render_json};
use super::edit_file;

/// How an agent's config holds its MCP servers.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ServerFile {
    /// A JSON object of servers under this top-level key (`mcpServers`, OpenCode's `mcp`).
    Json(&'static str),
    /// Codex's `[mcp_servers]` TOML table.
    Toml,
}

/// The entry named `name`, as stored (Codex's TOML as JSON); `None` when the file or the entry is
/// not there.
pub fn read_server(path: &Path, file: ServerFile, name: &str) -> Result<Option<Value>> {
    let text = match std::fs::read_to_string(path) {
        Ok(text) => text,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(e).with_context(|| format!("reading {}", path.display())),
    };
    read_server_in(path, file, name, &text)
}

fn read_server_in(path: &Path, file: ServerFile, name: &str, text: &str) -> Result<Option<Value>> {
    if text.trim().is_empty() {
        return Ok(None);
    }
    match file {
        ServerFile::Json(key) => {
            let doc: Value = serde_json::from_str(text)
                .with_context(|| format!("{} is not JSON", path.display()))?;
            Ok(doc.get(key).and_then(|servers| servers.get(name)).cloned())
        }
        ServerFile::Toml => {
            let doc: toml::Table =
                toml::from_str(text).with_context(|| format!("{} is not TOML", path.display()))?;
            Ok(doc
                .get("mcp_servers")
                .and_then(|servers| servers.get(name))
                .map(|entry| serde_json::to_value(entry).unwrap_or(Value::Null)))
        }
    }
}

/// `text` with the entry `name` set to `entry` (`None`: removed), the rest as it was. An entry
/// already there that `allowed` refuses fails with [`is_foreign`].
pub fn render_server(
    path: &Path,
    file: ServerFile,
    text: &str,
    name: &str,
    entry: Option<&Value>,
    allowed: &dyn Fn(&Value) -> bool,
) -> Result<String> {
    if let Some(found) = read_server_in(path, file, name, text)?
        && !allowed(&found)
    {
        return Err(ForeignEntry.into());
    }
    match file {
        ServerFile::Json(key) => render_json(path, key, text, &|servers: &mut Ordered<Value>| {
            match entry {
                Some(entry) => servers.insert(name, entry.clone()),
                None => servers.remove(name),
            }
            Ok(())
        }),
        ServerFile::Toml => render_toml_entry(path, text, name, entry),
    }
}

/// [`render_server`] into the file, under the editors' guarantees (module docs). A TOML file
/// (Codex's) is edited under the lock every cmux writer of it takes.
pub fn edit_server(
    path: &Path,
    file: ServerFile,
    name: &str,
    entry: Option<&Value>,
    allowed: &dyn Fn(&Value) -> bool,
) -> Result<()> {
    let lock = match file {
        ServerFile::Toml => {
            path.parent().map(|dir| dir.join(cmux_tui_platform::codex_config_lock::LOCK_FILE))
        }
        ServerFile::Json(_) => None,
    };
    edit_file(path, lock.as_deref(), |text| render_server(path, file, text, name, entry, allowed))
}

/// Whether `error` is the refusal of an entry `allowed` did not allow.
pub fn is_foreign(error: &anyhow::Error) -> bool {
    error.downcast_ref::<ForeignEntry>().is_some()
}

/// Codex's table for `entry` (`command`, `args`, `env`), through `toml_edit` so the person's
/// comments and order stay.
fn render_toml_entry(path: &Path, text: &str, name: &str, entry: Option<&Value>) -> Result<String> {
    let mut doc: toml_edit::DocumentMut =
        text.parse().with_context(|| format!("{} is not TOML", path.display()))?;
    let servers = doc.entry("mcp_servers").or_insert_with(|| {
        let mut t = toml_edit::Table::new();
        t.set_implicit(true);
        toml_edit::Item::Table(t)
    });
    let Some(servers) = servers.as_table_mut() else {
        bail!("mcp_servers in {} is not a table", path.display());
    };
    let Some(entry) = entry else {
        servers.remove(name);
        return Ok(doc.to_string());
    };
    let mut table = toml_edit::Table::new();
    if let Some(command) = entry.get("command").and_then(Value::as_str) {
        table.insert("command", toml_edit::value(command));
    }
    let mut args = toml_edit::Array::new();
    for arg in entry.get("args").and_then(Value::as_array).into_iter().flatten() {
        if let Some(arg) = arg.as_str() {
            args.push(arg);
        }
    }
    table.insert("args", toml_edit::value(args));
    if let Some(env) = entry.get("env").and_then(Value::as_object).filter(|env| !env.is_empty()) {
        let mut vars = toml_edit::InlineTable::new();
        for (k, v) in env {
            if let Some(v) = v.as_str() {
                vars.insert(k, v.into());
            }
        }
        table.insert("env", toml_edit::value(vars));
    }
    servers.insert(name, toml_edit::Item::Table(table));
    Ok(doc.to_string())
}
