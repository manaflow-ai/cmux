//! `acpmux mac grants` / `acpmux mac revoke ID` (and `cmux mac …`): the folders this Mac lets the
//! person's other machines read, and the asks waiting on the card, read or narrowed in place in
//! this machine's read-grant store (`machine_read_grant.rs`); no daemon. No command makes a grant
//! or answers an ask: only the person in the cmux app here does, with Touch ID or their password.

use anyhow::Result;
use clap::Subcommand;
use serde_json::{Value, json};

#[derive(Subcommand)]
pub enum MacCmd {
    /// The folders your other machines may read here, and the asks waiting for you in the app.
    #[command(alias = "ls")]
    Grants,
    /// Stop a read grant at once, or drop a pending ask.
    #[command(alias = "rm")]
    Revoke {
        /// The grant's or the ask's id (`cmux mac grants` lists them).
        id: String,
    },
}

/// The time a grant or an ask shows: `until revoked`, or seconds as a UTC date.
fn when(at: Option<u64>) -> String {
    match at {
        None => "until revoked".to_owned(),
        Some(at) => chrono::DateTime::from_timestamp(at as i64, 0)
            .map(|t| format!("until {}", t.format("%Y-%m-%d %H:%MZ")))
            .unwrap_or_default(),
    }
}

pub(crate) fn run(cmd: MacCmd, json_out: bool) -> Result<()> {
    let value = match cmd {
        MacCmd::Grants => crate::machine_files::with_store(
            |store, now| json!({"grants": store.grants, "asks": store.shown(now)}),
        ),
        MacCmd::Revoke { id } => {
            crate::machine_files::with_store(|store, _| json!({"revoked": store.revoke(&id)}))
        }
    }
    .map_err(|e| anyhow::anyhow!(e))?;
    if json_out {
        crate::output::print_json(&value);
        return Ok(());
    }
    print!("{}", text(&value));
    Ok(())
}

/// What `grants` and `revoke` print.
pub(crate) fn text(value: &Value) -> String {
    let mut out = String::new();
    if let Some(revoked) = value.get("revoked").and_then(Value::as_bool) {
        out.push_str(if revoked { "revoked\n" } else { "no such grant or ask\n" });
        return out;
    }
    let field =
        |v: &Value, key: &str| v.get(key).and_then(Value::as_str).unwrap_or_default().to_owned();
    let grants = value.get("grants").and_then(Value::as_array).cloned().unwrap_or_default();
    if grants.is_empty() {
        out.push_str("no other machine may read a folder here\n");
    }
    for g in &grants {
        let who =
            Some(field(g, "name")).filter(|n| !n.is_empty()).unwrap_or_else(|| field(g, "machine"));
        let until = when(g.get("expires_at").and_then(Value::as_u64));
        out.push_str(&format!(
            "{}  {who}  reads {}  {until}\n",
            field(g, "id"),
            field(g, "folder")
        ));
    }
    for a in value.get("asks").and_then(Value::as_array).into_iter().flatten() {
        let who =
            Some(field(a, "name")).filter(|n| !n.is_empty()).unwrap_or_else(|| field(a, "machine"));
        let who = if who.is_empty() { "another computer".to_owned() } else { who };
        // Another program chose these names: no line break or invisible mark of theirs is printed.
        let (who, folder) = (who.escape_debug(), field(a, "folder"));
        let folder = folder.escape_debug();
        let what = match field(a, "kind").as_str() {
            "owner" => format!("asks to {} {folder} once", field(a, "action")),
            "trust" => format!("asks to trust {folder}"),
            _ => format!("asks to read {folder}"),
        };
        out.push_str(&format!(
            "{}  {who}  {what}  (answer it in the cmux app here)\n",
            field(a, "id")
        ));
    }
    out
}

#[cfg(all(test, acpmux_tests_cli))]
mod tests {
    use super::*;

    #[test]
    fn mac_grants_text_names_grants_and_asks() {
        let value = json!({
            "grants": [{"id": "g1", "machine": "vm-1", "name": "cloud-1", "folder": "/Users/p/src"}],
            "asks": [
                {"id": "a1", "kind": "read", "machine": "vm-2", "action": "fs.read", "folder": "/Users/p/doc", "at": 1},
                {"id": "a2", "kind": "owner", "machine": "vm-1", "name": "cloud-1", "action": "fs.read", "folder": "/Users/p/.ssh/config", "at": 1}
            ]
        });
        let shown = text(&value);
        assert!(shown.contains("g1  cloud-1  reads /Users/p/src  until revoked"), "{shown}");
        assert!(shown.contains("a1  vm-2  asks to read /Users/p/doc"), "{shown}");
        assert!(
            shown.contains("a2  cloud-1  asks to fs.read /Users/p/.ssh/config once"),
            "{shown}"
        );
        let odd = json!({"kind": "trust", "folder": "/p/safe\nyours \u{202e}gpj"});
        let odd = text(&json!({"asks": [odd]}));
        assert!(
            odd.contains(r"another computer  asks to trust /p/safe\nyours \u{202e}gpj"),
            "{odd}"
        );
        assert_eq!(text(&json!({"revoked": false})), "no such grant or ask\n");
        assert!(text(&json!({"grants": [], "asks": []})).starts_with("no other machine"));
    }

    #[test]
    fn mac_grants_and_revoke_parse() {
        use clap::Parser;
        let cli =
            crate::cli::command::Cli::try_parse_from(["acpmux", "mac", "revoke", "g1"]).unwrap();
        assert!(matches!(
            cli.command,
            Some(crate::cli::command::Command::Mac(MacCmd::Revoke { ref id })) if id == "g1"
        ));
        let cli = crate::cli::command::Cli::try_parse_from(["acpmux", "mac", "grants"]).unwrap();
        assert!(matches!(cli.command, Some(crate::cli::command::Command::Mac(MacCmd::Grants))));
    }
}
