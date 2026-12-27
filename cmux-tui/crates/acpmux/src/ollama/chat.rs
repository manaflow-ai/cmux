//! The Ollama agent's requests to a server's native API: what a model can do (`/api/show`) and one
//! streamed answer (`/api/chat`). The server is the person's own Ollama, or ollama.com with their
//! `OLLAMA_API_KEY` for a cloud model that server does not run.

use cmux_json::{JsonGet as _, JsonSet as _};
use serde_json::{Value, json};
use std::time::{Duration, Instant};

use super::store::{Message, ToolCall};
use super::{CLOUD, SERVER_TIMEOUT, Survey, is_loopback};

/// An ACP error: its code and what it says.
pub(super) type Failure = (i64, String);
pub(super) const AUTH_REQUIRED: i64 = -32000;
pub(super) const INTERNAL: i64 = -32603;

/// The context asked for a local model when its server names none of its own: Ollama's default on
/// a small machine is 4096 tokens, which an agent fills with its first file.
const LOCAL_CONTEXT: u64 = 32_768;
/// The context assumed of a model whose server names none.
const UNKNOWN_CONTEXT: u64 = 32_768;
/// The level names of a model whose thinking is only on or off.
const OFF: &str = "off";
const ON: &str = "thinking";

// timeout: silence, not length: a large model loads from disk for minutes before its first word.
const SILENCE: Duration = Duration::from_secs(15 * 60);

/// The waits before a busy server (502, 503) is asked again; after the last the person is told.
const BUSY_WAITS: [Duration; 3] =
    // timeout: pauses between tries, not bounds: no request is cut short by them.
    [Duration::from_millis(500), Duration::from_secs(2), Duration::from_secs(5)];
const UNSENT: &str = "The request to Ollama could not be made.";
const UNREADABLE: &str = "Ollama sent an answer that cannot be read.";

/// Where a model runs, and its name there.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) struct Route {
    base: String,
    key: Option<String>,
    pub model: String,
    pub cloud: bool,
}

impl Route {
    /// The person's server runs its own models, and ollama.com's when it is signed in; without
    /// that a key reaches ollama.com, which has the same models under their plain names.
    pub fn new(survey: &Survey, key: Option<&str>, name: &str) -> Route {
        let plain = name.strip_suffix(":cloud").or_else(|| name.strip_suffix("-cloud"));
        // A listed model is what its server says: a local one may be named like a cloud one.
        let listed = survey.models.iter().find(|m| m.name == name);
        let cloud = listed.map_or(plain.is_some(), |m| m.cloud);
        match (key, cloud && survey.signed_in != Some(true)) {
            (Some(key), true) => Route {
                base: CLOUD.into(),
                key: Some(key.to_owned()),
                model: plain.unwrap_or(name).to_owned(),
                cloud,
            },
            _ => Route { base: survey.base.clone(), key: None, model: name.to_owned(), cloud },
        }
    }

    fn post(&self, path: &str, body: &Value, bound: Option<Duration>) -> Result<Post, Failure> {
        let failed = |_: reqwest::Error| (INTERNAL, UNSENT.to_owned());
        let _ = rustls::crypto::ring::default_provider().install_default();
        let mut client = crate::happy_dial::http_client()
            .read_timeout(SILENCE)
            .redirect(reqwest::redirect::Policy::none());
        if is_loopback(&self.base) {
            client = client.no_proxy();
        }
        let mut request =
            client.build().map_err(failed)?.post(format!("{}{path}", self.base)).json(body);
        if let Some(key) = &self.key {
            request = request.bearer_auth(key);
        }
        Ok(Post { request, bound, route: self.clone() })
    }

    /// The model's thinking levels and context, as the server tells them now.
    pub async fn ability(&self, known: Option<&super::Model>) -> Ability {
        let shown =
            match self.post("/api/show", &json!({"model": self.model}), Some(SERVER_TIMEOUT)) {
                Ok(post) => match post.send().await {
                    Ok(answer) => answer.json::<Value>().await.unwrap_or_default(),
                    Err(_) => Value::Null,
                },
                Err(_) => Value::Null,
            };
        let mut ability = Ability::read(&shown, known, self.cloud);
        if ability.num_ctx.is_some()
            && let Some(loaded) = self.loaded_context().await
            && loaded >= ability.window
        {
            // It runs with more already: naming another size would load it again.
            (ability.window, ability.num_ctx) = (loaded, None);
        }
        ability
    }

    /// The context the model runs with now, when it is loaded.
    async fn loaded_context(&self) -> Option<u64> {
        let client = super::client(SERVER_TIMEOUT, is_loopback(&self.base)).ok()?;
        let running =
            super::json_of(client.get(format!("{}/api/ps", self.base)).send().await).await?;
        let same = |model: &&Value| model["name"] == self.model.as_str();
        running.get_array("models").iter().find(same)?.get_u64("context_length")
    }

    /// Streams one answer to `messages` into `answer`, telling `heard` each new piece. Dropped, it
    /// closes the connection, which stops the model.
    pub async fn answer(
        &self,
        ask: &Ask<'_>,
        answer: &mut Message,
        mut heard: impl FnMut(Piece<'_>),
    ) -> Result<Ended, Failure> {
        let post = self.post("/api/chat", &ask.body(&self.model, true), None)?;
        let mut response = post.send().await?;
        let mut ended = None;
        let mut held = Vec::new();
        loop {
            let chunk = response
                .chunk()
                .await
                .map_err(|_| (INTERNAL, "Ollama stopped answering part way.".to_owned()))?;
            let last = chunk.is_none();
            held.extend_from_slice(&chunk.unwrap_or_default());
            let whole = if last {
                held.len()
            } else {
                held.iter().rposition(|b| *b == b'\n').map_or(0, |at| at + 1)
            };
            let lines: Vec<u8> = held.drain(..whole).collect();
            for line in lines.split(|b| *b == b'\n').filter(|line| !line.is_empty()) {
                let event: Value =
                    serde_json::from_slice(line).map_err(|_| (INTERNAL, UNREADABLE.to_owned()))?;
                if let Some(error) = event.get_str("error") {
                    return Err(self.refused(None, error));
                }
                hear(&event, answer, &mut heard);
                if event.get_bool("done") == Some(true) {
                    ended = Some(Ended {
                        tokens: event.get_u64("prompt_eval_count").unwrap_or(0)
                            + event.get_u64("eval_count").unwrap_or(0),
                        cut_short: event.get_str("done_reason") == Some("length"),
                    });
                }
            }
            if last {
                break;
            }
        }
        ended.ok_or_else(|| (INTERNAL, "Ollama ended its answer part way".into()))
    }

    /// One whole answer, within `bound`.
    pub async fn whole(&self, ask: &Ask<'_>, bound: Duration) -> Result<Message, Failure> {
        let post = self.post("/api/chat", &ask.body(&self.model, false), Some(bound))?;
        let answer: Value =
            post.send().await?.json().await.map_err(|_| (INTERNAL, UNREADABLE.to_owned()))?;
        let mut message = Message::new("assistant", "");
        hear(&answer, &mut message, &mut |_| {});
        Ok(message)
    }

    /// What the person is told when the server refuses: what they can do about it, never the
    /// server's own words. `status` is `None` for an error in a stream that had begun.
    fn refused(&self, status: Option<u16>, said: &str) -> Failure {
        let said = said.to_lowercase();
        let model = &self.model;
        // Its words are in Ollama's own log.
        eprintln!("Ollama refused {model}: status {}", status.unwrap_or(200));
        let tell = match status {
            Some(401) => {
                let fix = if self.base == CLOUD {
                    format!(
                        "ollama.com did not accept your API key. Replace it, or remove it and run \
                         `{}` to sign in.",
                        super::LOGIN
                    )
                } else {
                    format!("Run `{}` to sign in.", super::LOGIN)
                };
                return (AUTH_REQUIRED, format!("Authentication required: {fix}"));
            }
            // An older Ollama says 403 for a model outside the plan.
            _ if status == Some(402) || said.contains("subscription") => format!(
                "Your Ollama account's plan or credit does not cover {model}. Add credit or a plan \
                 at https://ollama.com/plans, or pick a model on your own machine: those are free."
            ),
            Some(403) => format!(
                "Your Ollama account or its settings do not allow {model}. Pick another model."
            ),
            Some(404) => {
                format!(
                    "Ollama does not have {model}. Pull it with `ollama pull`, or pick another."
                )
            }
            Some(413) => "This message is too large for Ollama. Send less at once.".into(),
            Some(429) => {
                "Ollama's usage limit is reached. The models on your own machine have none.".into()
            }
            Some(502 | 503) => "Ollama is busy or cannot be reached.".into(),
            _ if said.contains("memory") => format!(
                "{model} needs more memory than the machine it runs on has free. Pick a smaller \
                 model."
            ),
            _ if said.contains("not support tools") => {
                format!("{model} cannot use tools, which this agent needs. Pick another model.")
            }
            _ => format!("Ollama could not run {model}. Another model may work."),
        };
        (INTERNAL, tell)
    }
}

struct Post {
    request: reqwest::RequestBuilder,
    /// How long all of it may take: every try, the pauses between them and the answer's body.
    bound: Option<Duration>,
    route: Route,
}

impl Post {
    /// Asks again by itself while the server says it is busy, which ran nothing yet.
    async fn send(self) -> Result<reqwest::Response, Failure> {
        let mut waits = BUSY_WAITS.iter();
        let ends = self.bound.map(|bound| Instant::now() + bound);
        loop {
            let again = self.request.try_clone();
            let mut request = again.ok_or_else(|| (INTERNAL, UNSENT.to_owned()))?;
            if let Some(ends) = ends {
                request = request.timeout(ends.saturating_duration_since(Instant::now()));
            }
            let response = request
                .send()
                .await
                .map_err(|_| (INTERNAL, format!("No Ollama answers at {}.", self.route.base)))?;
            let status = response.status().as_u16();
            if response.status().is_success() {
                return Ok(response);
            }
            // Chats refused together do not all come back at once.
            let wait =
                waits.next().map(|wait| wait.mul_f64(1.0 + crate::peer_link::jitter() / 2.0));
            if let Some(wait) = wait
                && matches!(status, 502 | 503)
                && ends.is_none_or(|ends| Instant::now() + wait < ends)
            {
                tokio::time::sleep(wait).await;
                continue;
            }
            let said = response.json::<Value>().await.unwrap_or_default();
            let said = said.get_str("error").unwrap_or_default();
            return Err(self.route.refused(Some(status), said));
        }
    }
}

/// A new piece of an answer.
pub(super) enum Piece<'a> {
    Text(&'a str),
    Thought(&'a str),
}

fn hear(event: &Value, answer: &mut Message, heard: &mut impl FnMut(Piece<'_>)) {
    let said = &event["message"];
    if let Some(thought) = said["thinking"].as_str().filter(|t| !t.is_empty()) {
        answer.thinking.push_str(thought);
        heard(Piece::Thought(thought));
    }
    if let Some(text) = said["content"].as_str().filter(|t| !t.is_empty()) {
        answer.content.push_str(text);
        heard(Piece::Text(text));
    }
    for call in said["tool_calls"].as_array().into_iter().flatten() {
        let Ok(mut call) = serde_json::from_value::<ToolCall>(call.clone()) else { continue };
        if call.id.is_empty() {
            call.id = format!("call_{}", uuid::Uuid::now_v7().simple());
        }
        answer.tool_calls.push(call);
    }
}

pub(super) struct Ended {
    /// What the prompt and the answer filled of the context.
    pub tokens: u64,
    /// The answer stopped at the model's length limit.
    pub cut_short: bool,
}

/// One request of `/api/chat`.
pub(super) struct Ask<'a> {
    pub system: &'a str,
    pub messages: &'a [Message],
    pub tools: &'a [Value],
    pub think: Option<Value>,
    pub num_ctx: Option<u64>,
    pub vision: bool,
}

impl Ask<'_> {
    fn body(&self, model: &str, stream: bool) -> Value {
        let mut messages = vec![Message::new("system", self.system)];
        messages.extend(self.messages.iter().cloned().map(|mut message| {
            if !self.vision && !message.images.is_empty() {
                message.images.clear();
                message
                    .content
                    .push_str("\n[An image was attached, but this model cannot see images.]");
            }
            message
        }));
        let mut body = json!({"model": model, "messages": messages, "stream": stream});
        if !self.tools.is_empty() {
            body.set("tools", json!(self.tools));
        }
        if let Some(think) = &self.think {
            body.set("think", think.clone());
        }
        if let Some(size) = self.num_ctx {
            body.set("options", json!({"num_ctx": size}));
        }
        body
    }
}

/// What a model can do on its server.
#[derive(Clone, Debug, Default, PartialEq)]
pub(super) struct Ability {
    /// Its thinking levels, as the picker names them; none for a model that does not think.
    pub levels: Vec<String>,
    pub default_level: Option<String>,
    /// The tokens its context holds.
    pub window: u64,
    /// The context to ask for; `None` leaves the server's.
    pub num_ctx: Option<u64>,
    pub vision: bool,
}

impl Ability {
    fn read(shown: &Value, known: Option<&super::Model>, cloud: bool) -> Ability {
        let can = |what: &str| {
            shown["capabilities"].as_array().is_some_and(|all| all.iter().any(|c| c == what))
        };
        let thinks = can("thinking") || known.is_some_and(|m| m.reasoning);
        let thinking = shown.get("thinking").unwrap_or(&Value::Null);
        let (levels, default_level) = match thinking.get_array("values") {
            values @ [_, ..] => {
                (values.iter().filter_map(level).collect(), thinking.get("default").and_then(level))
            }
            [] if thinks => (vec![OFF.into(), ON.into()], Some(ON.into())),
            [] => (Vec::new(), None),
        };
        let most = shown["model_info"]
            .as_object()
            .and_then(|info| info.iter().find(|(key, _)| key.ends_with(".context_length")))
            .and_then(|(_, size)| size.as_u64())
            .or_else(|| known.and_then(|m| m.context))
            .filter(|size| *size > 0);
        let serving = shown["serving_context_length"].as_u64().filter(|size| *size > 0);
        let (window, num_ctx) = match (serving, cloud) {
            (Some(size), _) => (size, None),
            (None, true) => (most.unwrap_or(UNKNOWN_CONTEXT), None),
            (None, false) => {
                let size = most.unwrap_or(LOCAL_CONTEXT).min(LOCAL_CONTEXT);
                (size, Some(size))
            }
        };
        let vision = can("vision") || known.is_some_and(|m| m.vision);
        Ability { levels, default_level, window, num_ctx, vision }
    }

    /// `/api/chat`'s `think` for the picked `level`; `None` leaves the model's default.
    pub fn think(&self, level: Option<&str>) -> Option<Value> {
        let level = level.filter(|picked| self.levels.iter().any(|l| l == picked))?;
        Some(match level {
            OFF => json!(false),
            ON => json!(true),
            level => json!(level),
        })
    }
}

fn level(value: &Value) -> Option<String> {
    match value {
        Value::Bool(on) => Some(if *on { ON } else { OFF }.into()),
        Value::String(name) => Some(name.clone()),
        _ => None,
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "chat_tests.rs"]
mod tests;
