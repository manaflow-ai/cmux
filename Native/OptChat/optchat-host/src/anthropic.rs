//! The compactor's model over the Anthropic Messages API (`POST /v1/messages`),
//! through the team model pool by default. Rust has no official Anthropic SDK,
//! so this is raw HTTP with a blocking client.

use serde_json::{json, Value};

use optchat_core::CompactRequest;

use crate::config::Config;
use crate::model::{CompactModel, Followup, ModelError, Reply};

const API_VERSION: &str = "2023-06-01";
/// The team model pool picks the upstream by client: a request it cannot
/// identify as Claude Code goes to the Codex backend (and fails there), so
/// the request says it is a Claude client. Other endpoints ignore the header.
pub const AGENT_HEADER: (&str, &str) = ("x-cmux-pool-agent", "claude");

/// The team gateway's session header: a caller that names its conversation
/// keeps it on one subscription account, so its prompt cache keeps hitting.
pub const SESSION_HEADER: &str = "x-cmux-pool-session";

/// The session key of a Messages `body` for `scope` (`chief`, `compactor`,
/// `eval`): a hash of its system prompt, and of its first message too when
/// `per_conversation` (callers that run many conversations in parallel). A
/// Chief's system prompt is constant for the host's life, so all its turns
/// share one key.
pub fn session_key(scope: &str, body: &Value, per_conversation: bool) -> String {
    // FNV-1a: stable across builds and machines, no dependency.
    let mut h: u64 = 0xcbf29ce484222325;
    let mut eat = |bytes: &[u8]| {
        for b in bytes {
            h = (h ^ *b as u64).wrapping_mul(0x100000001b3);
        }
        h = (h ^ 0xff).wrapping_mul(0x100000001b3);
    };
    eat(scope.as_bytes());
    eat(body
        .get("system")
        .map(|s| s.to_string())
        .unwrap_or_default()
        .as_bytes());
    if per_conversation {
        let first = body
            .get("messages")
            .and_then(|m| m.get(0))
            .map(|m| m.to_string())
            .unwrap_or_default();
        eat(first.as_bytes());
    }
    format!("optchat-{scope}-{h:016x}")
}
/// How much of an error body a failure report keeps.
const ERROR_BODY: usize = 600;

/// The beta that enables server-side `fallbacks: "default"`.
const SERVER_FALLBACK_BETA: &str = "server-side-fallback-2026-07-01";

pub struct AnthropicModel {
    agent: ureq::Agent,
    url: String,
    key: String,
    model: String,
    effort: Option<String>,
    max_tokens: u32,
    server_fallback: bool,
    tools: Option<Value>,
}

impl AnthropicModel {
    /// The compactor's model (`config.model`).
    pub fn new(config: &Config) -> AnthropicModel {
        AnthropicModel::with_model(config, &config.model)
    }

    /// The same client for another model id (the refusal fallback).
    pub fn with_model(config: &Config, model: &str) -> AnthropicModel {
        AnthropicModel {
            agent: ureq::AgentBuilder::new()
                .timeout(config.http_timeout)
                .build(),
            url: format!("{}/v1/messages", config.base_url.trim_end_matches('/')),
            key: config.api_key.clone(),
            model: model.to_owned(),
            effort: config.effort.clone(),
            max_tokens: config.max_tokens,
            server_fallback: config.server_fallback,
            tools: config.tools.clone(),
        }
    }

    /// The request body (spec 3.3 and 4, gist 3c190e0): the turns' system
    /// prompt and tools (never called: `tool_choice` none), so a compaction
    /// reads them from the turns' cache entry; then its view in blocks of 4
    /// lines, one mark on the last whole block; then the task. The system
    /// prompt carries a mark and the request's end another (the top-level
    /// automatic `cache_control`), so size-loop retries read the call
    /// before them. Three breakpoints of the four allowed. No 1-hour entries:
    /// they cost twice the input to write.
    pub fn body(&self, request: &CompactRequest, followups: &[Followup]) -> Value {
        let pieces = optchat_core::block_pieces(&request.context);
        let whole = pieces.len() - 1;
        let mut content: Vec<Value> = pieces
            .into_iter()
            .enumerate()
            .map(|(k, piece)| {
                if whole > 0 && k + 1 == whole {
                    json!({"type": "text", "text": piece, "cache_control": {"type": "ephemeral"}})
                } else {
                    json!({"type": "text", "text": piece})
                }
            })
            .collect();
        content.push(json!({"type": "text", "text": request.step}));
        // A size retry is a fresh call (the reference client's way): the
        // same content, which reads the cache, and the last retry note; the
        // model does not see its own long line.
        if let Some(f) = followups.last() {
            content.push(json!({"type": "text", "text": f.retry}));
        }
        let messages = vec![json!({"role": "user", "content": content})];
        let mut body = json!({
            "model": self.model,
            "max_tokens": self.max_tokens,
            "system": [{"type": "text", "text": request.system, "cache_control": {"type": "ephemeral"}}],
            "messages": messages,
            "cache_control": {"type": "ephemeral"},
        });
        if let Some(tools) = &self.tools {
            body["tools"] = tools.clone();
            body["tool_choice"] = json!({"type": "none"});
        }
        if let Some(effort) = &self.effort {
            body["output_config"] = json!({"effort": effort});
        }
        if self.server_fallback {
            body["fallbacks"] = json!("default");
        }
        body
    }
}

fn clip(s: &str) -> &str {
    optchat_core::cut_at_bytes(s, ERROR_BODY)
}

impl CompactModel for AnthropicModel {
    fn call(&self, request: &CompactRequest, followups: &[Followup]) -> Result<Reply, ModelError> {
        let response = self
            .agent
            .post(&self.url)
            .set("x-api-key", &self.key)
            .set("anthropic-version", API_VERSION)
            .set(AGENT_HEADER.0, AGENT_HEADER.1);
        let body = self.body(request, followups);
        let response = response.set(SESSION_HEADER, &session_key("compactor", &body, false));
        let response = if self.server_fallback {
            response.set("anthropic-beta", SERVER_FALLBACK_BETA)
        } else {
            response
        }
        .send_json(body);
        let value: Value = match response {
            Ok(r) => r
                .into_json()
                .map_err(|e| ModelError::new(format!("bad response body: {e}")))?,
            Err(ureq::Error::Status(code, r)) => {
                let wait = r
                    .header("retry-after")
                    .and_then(|v| v.trim().parse::<f64>().ok())
                    .filter(|s| s.is_finite() && *s >= 0.0)
                    .map(std::time::Duration::from_secs_f64);
                let text = r.into_string().unwrap_or_default();
                let error = ModelError::new(format!("HTTP {code}: {}", clip(&text)));
                return Err(match wait {
                    Some(wait) => error.with_retry_after(wait),
                    None => error,
                });
            }
            Err(e) => return Err(ModelError::new(e.to_string())),
        };
        parse(value)
    }
}

/// The reply's text and its raw content. A refusal or a reply cut by
/// `max_tokens` is a failure: a partial line must never become a node.
fn parse(value: Value) -> Result<Reply, ModelError> {
    match value["stop_reason"].as_str() {
        Some("refusal") => {
            return Err(ModelError::refusal(format!(
                "refused: {}",
                value["stop_details"]
            )));
        }
        Some("max_tokens") => return Err(ModelError::new("reply hit max_tokens")),
        _ => {}
    }
    let content = value
        .get("content")
        .cloned()
        .filter(Value::is_array)
        .ok_or_else(|| {
            ModelError::new(format!(
                "no content in response: {}",
                clip(&value.to_string())
            ))
        })?;
    let text: String = content
        .as_array()
        .into_iter()
        .flatten()
        .filter(|b| b["type"] == "text")
        .filter_map(|b| b["text"].as_str())
        .collect();
    Ok(Reply { text, content })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::config::api_key;
    use optchat_core::NodeId;

    fn request() -> CompactRequest {
        CompactRequest {
            imported: false,
            node: NodeId::new(0, 3),
            system: "SYS".into(),
            context: "<chat>\n</chat>".into(),
            step: "STEP".into(),
            cut: None,
        }
    }

    /// A base URL the person did not opt in for never gets their real key (cmux#13742); the
    /// official API does.
    #[test]
    fn a_custom_url_gets_no_real_key_without_the_opt_in() {
        let env = |k: &str| (k == "ANTHROPIC_API_KEY").then(|| "sk-real".to_string());
        assert_eq!(
            api_key("http://typo.example:8080", env),
            crate::config::POOL_PROXY_KEY
        );
        assert_eq!(api_key(crate::config::DEFAULT_BASE_URL, env), "sk-real");
        assert_eq!(api_key("https://api.anthropic.com/", env), "sk-real");
        let explicit = |k: &str| (k == crate::config::API_KEY_ENV).then(|| "sk-for-gw".to_string());
        assert_eq!(api_key("http://gw.example", explicit), "sk-for-gw");
    }

    /// Audit round 2: the key was the constant "model pool", so any other
    /// base URL answered every compactor call with a 401, forever.
    #[test]
    fn the_configured_key_is_sent() {
        use std::io::{BufRead, BufReader, Read, Write};
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let base_url = format!("http://{}", listener.local_addr().unwrap());
        let server = std::thread::spawn(move || {
            let (stream, _) = listener.accept().unwrap();
            let mut reader = BufReader::new(stream.try_clone().unwrap());
            let mut key = String::new();
            let mut agent = String::new();
            let mut length = 0usize;
            loop {
                let mut line = String::new();
                reader.read_line(&mut line).unwrap();
                let line = line.trim_end();
                if line.is_empty() {
                    break;
                }
                let lower = line.to_ascii_lowercase();
                if let Some(v) = lower.strip_prefix("x-api-key:") {
                    key = line[line.len() - v.trim_start().len()..].to_owned();
                }
                if let Some(v) = lower.strip_prefix("x-cmux-pool-agent:") {
                    agent = v.trim().to_owned();
                }
                if let Some(v) = lower.strip_prefix("content-length:") {
                    length = v.trim().parse().unwrap();
                }
            }
            let mut body = vec![0; length];
            reader.read_exact(&mut body).unwrap();
            let reply = json!({"stop_reason": "end_turn", "content": [{"type": "text", "text": "user: hi"}]}).to_string();
            write!(
                &stream,
                "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{reply}",
                reply.len()
            )
            .unwrap();
            (key, agent)
        });
        let config = Config {
            // A custom URL gets the person's key only with the opt-in (cmux#13742); without it,
            // the placeholder.
            api_key: api_key(&base_url, |k| match k {
                "ANTHROPIC_API_KEY" => Some("sk-real".to_string()),
                crate::config::SEND_KEY_ENV => Some("1".to_string()),
                _ => None,
            }),
            base_url,
            ..Config::default()
        };
        let reply = AnthropicModel::new(&config).call(&request(), &[]).unwrap();
        assert_eq!(reply.text, "user: hi");
        // The model pool routes a request it cannot tell from Codex to Codex.
        assert_eq!(
            server.join().unwrap(),
            ("sk-real".to_owned(), "claude".to_owned())
        );
    }
}
