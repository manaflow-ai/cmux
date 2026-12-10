//! `acpmux machine-logout [--provider claude|codex|gemini|antigravity|opencode|pi|all]`: break
//! glass on the person's agent VM (the Mac's `cmux vm logout --machine vm_…` runs it there): sign
//! this machine out of each provider with the CLI's own logout, take its login files off, and read
//! back that none stays (`agent_login/machine_sign_out.rs`).
//!
//! With the daemon running it asks `_acpmux/agent_login/logout`, so every chat on the login reads
//! its sign-in again and its card says signed out. With no daemon it signs out here, the same
//! steps. It prints one line per provider (`--json`: `{ok, providers: [{provider, signedIn,
//! cliLogout, removed} | {provider, error, reason}]}`), paths only, never a value. Exit 0 when every
//! provider is signed out, 1 when any is not.

use serde_json::{Value, json};

use crate::agent_login::machine_sign_out::{self, PROVIDERS};
use crate::agent_login::{Agent, Cli};
use crate::rpc::method;

/// One provider's outcome as the report row.
async fn one(client: Option<&crate::client::Client>, agent: Agent) -> Value {
    let refused = |reason: &str, message: String| json!({"provider": agent.name(), "signedIn": Value::Null, "reason": reason, "error": message});
    if let Some(client) = client {
        return match client
            .request(method::MUX_AGENT_LOGIN_LOGOUT, json!({"agent": agent.name()}))
            .await
        {
            Ok(row) => row,
            Err(e) => {
                let data = e
                    .downcast_ref::<crate::client::DaemonError>()
                    .and_then(|d| d.0.data.as_ref())
                    .and_then(|d| d.get("reason"))
                    .and_then(Value::as_str)
                    .unwrap_or("failed")
                    .to_owned();
                refused(&data, format!("{e:#}"))
            }
        };
    }
    let cli = Cli { program: agent.program().to_owned(), ..Cli::default() };
    match machine_sign_out::sign_out(&cli, agent).await {
        Ok(done) => serde_json::to_value(done).unwrap_or(Value::Null),
        Err(e) => refused(e.reason, e.message),
    }
}

/// Parses `--provider` words; `None` names all.
pub fn agents(word: Option<&str>) -> Result<Vec<Agent>, String> {
    match word {
        None => Ok(PROVIDERS.to_vec()),
        Some(word) => machine_sign_out::providers(word).ok_or_else(|| {
            format!(
                "--provider {word:?}: one of claude, codex, gemini, antigravity, opencode, pi, all"
            )
        }),
    }
}

/// The report: `{ok, providers}`.
pub async fn report(agents: &[Agent]) -> Value {
    let daemon = crate::daemon::connect(false).await.ok();
    let mut rows = Vec::new();
    for agent in agents {
        rows.push(one(daemon.as_deref(), *agent).await);
    }
    let ok = rows.iter().all(|row| row["signedIn"] == false);
    json!({"ok": ok, "daemon": daemon.is_some(), "providers": rows})
}

/// Human lines for [`report`].
pub fn lines(report: &Value) -> Vec<String> {
    let rows = report["providers"].as_array().cloned().unwrap_or_default();
    rows.iter()
        .map(|row| {
            let name = row["provider"].as_str().unwrap_or("?");
            if row["signedIn"] == false {
                let removed = row["removed"].as_array().map_or(0, Vec::len);
                format!("{name}: signed out ({removed} login file(s) removed)")
            } else {
                format!("{name}: NOT signed out: {}", row["error"].as_str().unwrap_or("unknown"))
            }
        })
        .collect()
}

#[cfg(all(test, acpmux_tests_cli))]
mod tests {
    use super::*;

    #[test]
    fn provider_flag_and_lines() {
        // Every provider sign-out knows (#70583 added Antigravity and OpenCode to the 3, then Pi).
        assert_eq!(agents(None).unwrap(), PROVIDERS.to_vec());
        assert_eq!(agents(Some("all")).unwrap().len(), 6);
        assert_eq!(agents(Some("codex")).unwrap(), vec![Agent::Codex]);
        assert!(agents(Some("grok")).is_err());
        let report = json!({"ok": false, "providers": [
            {"provider": "claude", "signedIn": false, "removed": ["/h/.claude/.credentials.json"]},
            {"provider": "codex", "signedIn": null, "error": "codex is still signed in here: /h/.codex/auth.json"},
        ]});
        assert_eq!(
            lines(&report),
            [
                "claude: signed out (1 login file(s) removed)",
                "codex: NOT signed out: codex is still signed in here: /h/.codex/auth.json",
            ]
        );
    }
}
