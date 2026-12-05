//! Settings > Models' Local | Cloud table: for each agent family the connections list serves, what
//! serves its chats on this Mac and on Cloud machines, and whether a chat moves between the two and
//! keeps working (and why not). Read from the same connections the page lists (with the native CLI
//! sign-ins), never a fixed list of agents; the move answers use the transfer's own rules
//! ([`crate::agent_credentials::plan_stays_on_its_mac`], [`runs_on_the_target_s_login`]).
//!
//! [`runs_on_the_target_s_login`]: crate::agent_credentials::runs_on_the_target_s_login

use serde::Serialize;
use serde_json::Value;

/// One family's row (the page's `ModelMoveRow`, camelCase as the host passes it through).
#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct Row {
    pub family: String,
    /// The label of a family that names one connection (an endpoint profile), else none.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
    /// Connection ids serving this Mac's chats, in route order (the first is the one a chat uses).
    pub local: Vec<String>,
    /// Connection ids serving Cloud chats, in route order.
    pub cloud: Vec<String>,
    pub to_cloud: Move,
    pub to_local: Move,
}

#[derive(Debug, Clone, PartialEq, Serialize)]
pub(crate) struct Move {
    pub ok: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reason: Option<&'static str>,
}

impl Move {
    const OK: Self = Self { ok: true, reason: None };
    fn refused(reason: &'static str) -> Self {
        Self { ok: false, reason: Some(reason) }
    }
}

struct Listed<'a> {
    id: &'a str,
    label: &'a str,
    kind: &'a str,
    families: Vec<&'a str>,
    cloud_families: Vec<&'a str>,
    working: bool,
    enabled: bool,
    signed_in: bool,
    serves_cloud: bool,
    can_serve_cloud: bool,
}

fn strings(value: &Value) -> Vec<&str> {
    value.as_array().map(|list| list.iter().filter_map(Value::as_str).collect()).unwrap_or_default()
}

fn listed(connection: &Value) -> Option<Listed<'_>> {
    let families = strings(&connection["families"]);
    let cloud_families = match connection.get("cloud_families") {
        Some(list) if list.is_array() => strings(list),
        _ => families.clone(),
    };
    Some(Listed {
        id: connection["id"].as_str()?,
        label: connection["label"].as_str().unwrap_or_default(),
        kind: connection["kind"].as_str().unwrap_or_default(),
        families,
        cloud_families,
        working: connection["enabled"] == true && connection["signed_in"] == true,
        enabled: connection["enabled"] == true,
        signed_in: connection["signed_in"] == true,
        serves_cloud: connection["serves_cloud"] == true,
        can_serve_cloud: connection["can_serve_cloud"] == true,
    })
}

/// The table, from the connections reply's `connections` (ordered as routes are chosen).
pub(crate) fn rows(connections: &[Value]) -> Vec<Row> {
    let listed: Vec<Listed<'_>> = connections.iter().filter_map(listed).collect();
    let mut families: Vec<&str> = Vec::new();
    for connection in &listed {
        for family in connection.families.iter().chain(&connection.cloud_families) {
            if !families.contains(family) {
                families.push(family);
            }
        }
    }
    families
        .into_iter()
        .map(|family| {
            let local: Vec<&Listed<'_>> =
                listed.iter().filter(|c| c.working && c.families.contains(&family)).collect();
            let cloud: Vec<&Listed<'_>> = listed
                .iter()
                .filter(|c| c.working && c.serves_cloud && c.cloud_families.contains(&family))
                .collect();
            let to_cloud = if cloud.is_empty() {
                let mine = listed.iter().filter(|c| c.families.contains(&family));
                let mut mine = mine.peekable();
                if mine.peek().is_none() {
                    Move::refused("none")
                } else if listed
                    .iter()
                    .any(|c| c.families.contains(&family) && c.can_serve_cloud && !c.serves_cloud)
                {
                    Move::refused("cloud_off")
                } else if mine.all(|c| !c.can_serve_cloud) {
                    Move::refused("mac_only")
                } else if listed.iter().any(|c| {
                    c.cloud_families.contains(&family)
                        && c.serves_cloud
                        && c.enabled
                        && !c.signed_in
                }) {
                    Move::refused("signed_out")
                } else {
                    Move::refused("off")
                }
            } else if local.first().is_some_and(|c| c.kind == "chatgpt-plan")
                && crate::agent_credentials::plan_stays_on_its_mac(family)
            {
                Move::refused("plan_stays")
            } else {
                Move::OK
            };
            // Back on this Mac a chat runs on its route here, and a Claude chat on this Mac's own
            // login (listed as `claude-login`), so either way it needs a working connection here.
            let to_local = if local.is_empty() {
                Move::refused(if crate::agent_credentials::runs_on_the_target_s_login(family) {
                    "no_mac_login"
                } else {
                    "none"
                })
            } else {
                Move::OK
            };
            // An endpoint profile is its own family: name it by its connection.
            let label = listed
                .iter()
                .find(|c| c.kind == "endpoint" && c.families.as_slice() == [family])
                .map(|c| c.label.to_owned());
            Row {
                family: family.to_owned(),
                label,
                local: local.iter().map(|c| c.id.to_owned()).collect(),
                cloud: cloud.iter().map(|c| c.id.to_owned()).collect(),
                to_cloud,
                to_local,
            }
        })
        .collect()
}

#[cfg(all(test, acpmux_tests_server))]
mod tests {
    use super::*;
    use serde_json::json;

    fn row<'a>(rows: &'a [Row], family: &str) -> &'a Row {
        rows.iter().find(|row| row.family == family).expect(family)
    }

    fn connection(id: &str, kind: &str, families: &[&str], serves_cloud: bool, can: bool) -> Value {
        json!({"id": id, "label": id, "kind": kind, "families": families, "enabled": true,
               "signed_in": true, "serves_cloud": serves_cloud, "can_serve_cloud": can})
    }

    #[test]
    fn the_table_lists_only_the_families_its_connections_serve() {
        let rows = rows(&[
            connection("claude-login", "claude-login", &["claude"], false, false),
            connection("claude-token", "claude-token", &["claude"], true, true),
        ]);
        assert_eq!(rows.iter().map(|r| r.family.as_str()).collect::<Vec<_>>(), ["claude"]);
        let claude = row(&rows, "claude");
        assert_eq!(claude.local, ["claude-login", "claude-token"]);
        assert_eq!(claude.cloud, ["claude-token"]);
        assert_eq!((claude.to_cloud.ok, claude.to_local.ok), (true, true));
    }

    #[test]
    fn a_mac_only_login_cannot_take_a_chat_to_cloud() {
        let rows = rows(&[
            connection("codex-login", "codex-login", &["codex"], false, false),
            connection("claude-login", "claude-login", &["claude"], false, false),
        ]);
        assert_eq!(row(&rows, "codex").to_cloud, Move::refused("mac_only"));
        assert_eq!(row(&rows, "claude").to_cloud, Move::refused("mac_only"));
        assert!(row(&rows, "codex").to_local.ok);
    }

    #[test]
    fn a_connection_turned_off_for_cloud_says_so() {
        let rows = rows(&[connection("openai-key", "api-key", &["codex"], false, true)]);
        assert_eq!(row(&rows, "codex").to_cloud, Move::refused("cloud_off"));
    }

    #[test]
    fn a_codex_chat_on_a_chatgpt_plan_stays_on_its_mac() {
        let plan = connection("chatgpt", "chatgpt-plan", &["codex"], true, true);
        let rows = rows(std::slice::from_ref(&plan));
        assert_eq!(row(&rows, "codex").to_cloud, Move::refused("plan_stays"));
        // A key first in the order is the route a chat uses: that chat moves.
        let key = connection("openai-key", "api-key", &["codex"], true, true);
        let rows = super::rows(&[key, plan]);
        assert!(row(&rows, "codex").to_cloud.ok);
    }

    #[test]
    fn a_cloud_only_connection_cannot_bring_a_chat_home() {
        let mut token = connection("claude-token", "claude-token", &["claude"], true, true);
        let mut grok = connection("grok-plan", "grok-plan", &["grok"], true, true);
        token["signed_in"] = json!(false);
        grok["enabled"] = json!(false);
        let rows = rows(&[token, grok]);
        assert_eq!(row(&rows, "claude").to_local, Move::refused("no_mac_login"));
        assert_eq!(row(&rows, "grok").to_local, Move::refused("none"));
        assert_eq!(row(&rows, "claude").to_cloud, Move::refused("signed_out"));
        assert_eq!(row(&rows, "grok").to_cloud, Move::refused("off"));
    }

    #[test]
    fn cloud_families_and_endpoint_labels_come_from_their_connection() {
        let mut google = connection("google-key", "api-key", &["gemini"], true, true);
        google["cloud_families"] = json!(["gemini", "antigravity"]);
        let mut endpoint = connection("my-router", "endpoint", &["my-router"], false, false);
        endpoint["label"] = json!("My router");
        let rows = rows(&[google, endpoint]);
        assert_eq!(row(&rows, "antigravity").cloud, ["google-key"]);
        assert!(row(&rows, "antigravity").local.is_empty());
        assert_eq!(row(&rows, "my-router").label.as_deref(), Some("My router"));
        assert_eq!(row(&rows, "my-router").to_cloud, Move::refused("mac_only"));
    }

    /// The Settings gallery's `places` fixture (webviews `mockModels.places`) is this answer.
    #[test]
    fn the_settings_fixture_is_what_the_daemon_answers() {
        let mut google = connection("google-key", "api-key", &["gemini"], true, true);
        google["cloud_families"] = json!(["gemini", "antigravity"]);
        let rows = rows(&[
            connection("chatgpt", "chatgpt-plan", &["codex"], true, true),
            connection("claude-login", "claude-login", &["claude"], false, false),
            connection("claude-token", "claude-token", &["claude"], true, true),
            connection("grok-cli", "native-login", &["grok"], false, false),
            google,
        ]);
        let answer = serde_json::to_value(&rows).unwrap();
        assert_eq!(
            answer,
            json!([
                {"family": "codex", "local": ["chatgpt"], "cloud": ["chatgpt"],
                 "toCloud": {"ok": false, "reason": "plan_stays"}, "toLocal": {"ok": true}},
                {"family": "claude", "local": ["claude-login", "claude-token"], "cloud": ["claude-token"],
                 "toCloud": {"ok": true}, "toLocal": {"ok": true}},
                {"family": "grok", "local": ["grok-cli"], "cloud": [],
                 "toCloud": {"ok": false, "reason": "mac_only"}, "toLocal": {"ok": true}},
                {"family": "gemini", "local": ["google-key"], "cloud": ["google-key"],
                 "toCloud": {"ok": true}, "toLocal": {"ok": true}},
                {"family": "antigravity", "local": [], "cloud": ["google-key"],
                 "toCloud": {"ok": true}, "toLocal": {"ok": false, "reason": "none"}},
            ])
        );
    }
}
