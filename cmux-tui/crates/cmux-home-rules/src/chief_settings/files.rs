//! `HomeChiefFiles` (CmuxNextHomeEngine/HomeChiefFiles.swift): what a Chief's files say. The app reads
//! `optchat/engine.json`, `optchat/profile.json` and `acpmux/config.json` under the Chief's mux home and
//! passes their texts (none: the file cannot be read); this reads them in one op, so the snapshot, the
//! saved harness and the avatar come from the same read.

use super::engine::{Snapshot, engine_choice, route_configured};
use super::picture::{AvatarShown, avatar_shown};
use crate::ops::{self, OpError};
use serde::{Deserialize, Serialize};
use serde_json::Value;

/// `filesRead`'s request: the files' texts and the environment's CodeRouter route.
#[derive(Debug, Clone, Default, Deserialize)]
#[serde(default, rename_all = "camelCase")]
pub struct ReadRequest {
    /// `optchat/engine.json`.
    pub engine: Option<String>,
    /// `optchat/profile.json`.
    pub profile: Option<String>,
    /// `acpmux/config.json`.
    pub acpmux_config: Option<String>,
    /// `ACPMUX_CODEROUTER_CLAUDE_ROUTE` in the environment the Chief's acpmux inherits, when it is set.
    pub environment_route: Option<String>,
}

/// What the files say.
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Read {
    /// engine.json and profile.json as the card shows them (`engineChoice`), with the route.
    pub snapshot: Snapshot,
    /// engine.json's `harness`, the brain's saved choice; none when it saved none (or an empty one).
    pub harness: Option<String>,
    /// What profile.json's `avatar` shows (`avatarShown`).
    pub avatar: AvatarShown,
}

/// A file's JSON as it is; null when there is no text or it is no JSON.
pub fn json(text: Option<&str>) -> Value {
    text.and_then(|text| serde_json::from_str(text).ok()).unwrap_or(Value::Null)
}

/// [`Read`] of the files' texts.
pub fn read(request: &ReadRequest) -> Read {
    let choice = json(request.engine.as_deref());
    let profile = json(request.profile.as_deref());
    let config = json(request.acpmux_config.as_deref());
    let routed = route_configured(request.environment_route.as_deref(), &config);
    let harness = choice
        .get("harness")
        .and_then(Value::as_str)
        .filter(|harness| !harness.is_empty())
        .map(str::to_owned);
    Read {
        snapshot: engine_choice(&choice, &profile, routed),
        harness,
        avatar: avatar_shown(&profile),
    }
}

pub(super) fn call(name: &str, request: &Value) -> Result<Value, OpError> {
    match name {
        "filesRead" => ops::reply(&read(&ops::parse::<ReadRequest>(request)?)),
        _ => Err(OpError::Unknown),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn request(
        engine: Option<&str>,
        profile: Option<&str>,
        config: Option<&str>,
        route: Option<&str>,
    ) -> ReadRequest {
        ReadRequest {
            engine: engine.map(str::to_owned),
            profile: profile.map(str::to_owned),
            acpmux_config: config.map(str::to_owned),
            environment_route: route.map(str::to_owned),
        }
    }

    #[test]
    fn json_reads_text_or_null() {
        assert_eq!(json(None), Value::Null);
        assert_eq!(json(Some("not json")), Value::Null);
        assert_eq!(json(Some("")), Value::Null);
        assert_eq!(json(Some(r#"{"a":1}"#)), json!({"a": 1}));
    }

    #[test]
    fn no_files_read_as_nothing() {
        let read = read(&ReadRequest::default());
        assert_eq!(read.snapshot, engine_choice(&Value::Null, &Value::Null, false));
        assert_eq!(read.harness, None);
        assert_eq!(read.avatar, AvatarShown::None);
    }

    #[test]
    fn engine_and_profile_make_the_snapshot() {
        let engine = r#"{"harness":"codex","model":"gpt","effort":"high","speed":"fast","computer":"machine:1"}"#;
        let read = read(&request(Some(engine), Some(r#"{"avatar":"AB"}"#), None, None));
        assert_eq!(read.snapshot.harness.as_deref(), Some("codex"));
        assert_eq!(read.snapshot.model.as_deref(), Some("gpt"));
        assert_eq!(read.snapshot.avatar.as_deref(), Some("AB"));
        assert_eq!(read.snapshot.computer.as_deref(), Some("machine:1"));
        assert_eq!(read.harness.as_deref(), Some("codex"));
        assert_eq!(read.avatar, AvatarShown::Text { text: "AB".into() });
    }

    #[test]
    fn harness_needs_a_non_empty_string() {
        assert_eq!(read(&request(Some(r#"{"harness":""}"#), None, None, None)).harness, None);
        assert_eq!(read(&request(Some(r#"{"harness":3}"#), None, None, None)).harness, None);
        assert_eq!(read(&request(Some(r#"["harness"]"#), None, None, None)).harness, None);
        assert_eq!(read(&request(Some("{bad"), None, None, None)).harness, None);
    }

    #[test]
    fn avatar_picture_text_or_none() {
        let shown = |profile: &str| read(&request(None, Some(profile), None, None)).avatar;
        assert_eq!(
            shown(r#"{"avatar":"avatar.png"}"#),
            AvatarShown::Picture { file: "avatar.png".into() }
        );
        assert_eq!(shown(r#"{"avatar":"🐱"}"#), AvatarShown::Text { text: "🐱".into() });
        assert_eq!(shown(r#"{"avatar":""}"#), AvatarShown::None);
        assert_eq!(shown(r#"{"avatar":5}"#), AvatarShown::None);
        assert_eq!(shown(r#""avatar.png""#), AvatarShown::None);
    }

    #[test]
    fn route_from_environment_else_config() {
        let config = Some(r#"{"coderouterClaudeRoute":"claude-cr"}"#);
        let routed = |config: Option<&str>, route: Option<&str>| {
            read(&request(None, None, config, route)).snapshot.route_configured
        };
        assert!(routed(config, None));
        assert!(!routed(None, None));
        assert!(!routed(Some(r#"{"coderouterClaudeRoute":"  "}"#), None));
        assert!(!routed(config, Some(" ")), "a set environment value decides, blank or not");
        assert!(routed(None, Some("claude-cr")));
        assert!(!routed(Some("{bad"), None));
    }

    #[test]
    fn op_reads_camel_case() {
        let reply = call(
            "filesRead",
            &json!({"engine": r#"{"harness":"claude"}"#, "acpmuxConfig": r#"{"coderouterClaudeRoute":"r"}"#}),
        )
        .unwrap();
        assert_eq!(reply["harness"], "claude");
        assert_eq!(reply["snapshot"]["routeConfigured"], true);
        assert_eq!(reply["avatar"], json!({"kind": "none"}));
        assert!(matches!(call("nope", &json!({})), Err(OpError::Unknown)));
    }
}
