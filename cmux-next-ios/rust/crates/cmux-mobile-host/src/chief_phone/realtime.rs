//! The optional realtime engine (DESIGN section 4): OpenAI Realtime with `g711_ulaw` in and out
//! (the carrier's own audio, no transcoding) and the Chief as its one tool, `send_to_chief`, as
//! the iPhone's live call does. Only with the person's own key (`CMUX_CHIEF_PHONE_OPENAI_KEY`)
//! and `CMUX_CHIEF_PHONE_ENGINE=realtime`; never a cmux key, never the default.
//!
//! The model's voice answers small talk; everything about the person goes to the Chief through
//! the tool, whose answer it says. Caller speech over the model (`speech_started`) clears the
//! carrier's queue and cancels the model's response.

use std::sync::Arc;
use std::time::Duration;

use anyhow::{Context, Result};
use futures_util::{SinkExt, StreamExt};
use serde_json::{Value, json};
use tokio::sync::mpsc;
use tokio_tungstenite::tungstenite::Message;
use tokio_tungstenite::tungstenite::client::IntoClientRequest;

use super::call::{Ended, GREETING};
use super::chief::Chief;
use super::media::{self, InFrame};

const SITE: &str = "cmux_mobile_host::chief_phone::realtime";
pub const DEFAULT_URL: &str = "wss://api.openai.com/v1/realtime?model=gpt-realtime";
/// The Chief's whole answer to one tool call may take this long.
const TOOL_WAIT: Duration = Duration::from_secs(90);

const INSTRUCTIONS: &str = "You are the phone voice of the caller's Chief, their assistant on their Mac. \
Keep answers short and spoken. For anything about the caller (their work, memory, messages, tasks, \
calendar, files) call send_to_chief with what they asked and say the gist of its answer. \
Never confirm a risky action by voice: say it is in the app for them to approve.";

/// The person's own Realtime settings.
#[derive(Clone)]
pub struct RealtimeConfig {
    pub url: String,
    pub key: String,
    pub voice: String,
    pub max: Duration,
}

impl std::fmt::Debug for RealtimeConfig {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("RealtimeConfig")
            .field("url", &self.url)
            .field("voice", &self.voice)
            .finish_non_exhaustive()
    }
}

impl RealtimeConfig {
    /// Set only when the person chose the realtime engine and gave their own key.
    pub fn from_env() -> Option<Self> {
        let var = |name: &str| std::env::var(name).ok().filter(|v| !v.trim().is_empty());
        if var("CMUX_CHIEF_PHONE_ENGINE").as_deref() != Some("realtime") {
            return None;
        }
        Some(Self {
            url: var("CMUX_CHIEF_PHONE_REALTIME_URL").unwrap_or_else(|| DEFAULT_URL.to_owned()),
            key: var("CMUX_CHIEF_PHONE_OPENAI_KEY")?,
            voice: var("CMUX_CHIEF_PHONE_REALTIME_VOICE").unwrap_or_else(|| "alloy".to_owned()),
            max: Duration::from_secs(30 * 60),
        })
    }
}

/// The session's settings: μ-law both ways, server VAD, the Chief as a tool.
pub fn session_update(voice: &str) -> Value {
    json!({"type": "session.update", "session": {
        "instructions": INSTRUCTIONS,
        "voice": voice,
        "input_audio_format": "g711_ulaw",
        "output_audio_format": "g711_ulaw",
        "turn_detection": {"type": "server_vad"},
        "tool_choice": "auto",
        "tools": [{"type": "function", "name": "send_to_chief",
            "description": "Ask the caller's Chief (their assistant with their memory and tools) and get its answer.",
            "parameters": {"type": "object", "properties": {"request": {"type": "string",
                "description": "What the caller asked, in their words."}}, "required": ["request"]}}]
    }})
}

/// Runs one call on the realtime engine.
pub async fn run(
    mut incoming: mpsc::Receiver<String>,
    out: mpsc::Sender<String>,
    chief: Arc<dyn Chief>,
    config: RealtimeConfig,
) -> Ended {
    let model = match connect(&config).await {
        Ok(model) => model,
        Err(error) => {
            tracing::warn!(target: "chief_phone", "realtime engine unavailable: {error:#}");
            let _ = out.send(media::hangup()).await;
            return Ended::RoomClosed;
        }
    };
    let (mut to_model, mut from_model) = model.split();
    let send = |value: Value| Message::text(value.to_string());
    let _ = to_model.send(send(session_update(&config.voice))).await;
    let _ = to_model
        .send(send(json!({"type": "response.create", "response": {"instructions": format!("Say exactly: {GREETING}")}})))
        .await;
    let (tool_tx, mut tool_rx) = mpsc::channel::<Value>(8);
    let mut sid: Option<String> = None;
    let deadline = tokio::time::Instant::now() + config.max;
    let reason = loop {
        tokio::select! {
            frame = incoming.recv() => {
                let Some(text) = frame else { break Ended::RoomClosed };
                match media::parse(&text) {
                    InFrame::Start { stream_sid } => sid = stream_sid,
                    InFrame::Media(bytes) => {
                        use base64::Engine as _;
                        let audio = base64::engine::general_purpose::STANDARD.encode(bytes);
                        let _ = to_model.send(send(json!({"type": "input_audio_buffer.append", "audio": audio}))).await;
                    }
                    InFrame::Stop => break Ended::CarrierStop,
                    _ => {}
                }
            }
            frame = from_model.next() => {
                let Some(Ok(frame)) = frame else {
                    let _ = out.send(media::hangup()).await;
                    break Ended::RoomClosed;
                };
                let Message::Text(text) = frame else { continue };
                let Ok(event) = serde_json::from_str::<Value>(text.as_str()) else { continue };
                match event.get("type").and_then(Value::as_str).unwrap_or_default() {
                    "response.audio.delta" | "response.output_audio.delta" => {
                        if let Some(delta) = event.get("delta").and_then(Value::as_str) {
                            let mut frame = json!({"event": "media", "media": {"payload": delta}});
                            if let Some(sid) = &sid {
                                frame["streamSid"] = json!(sid);
                            }
                            let _ = out.send(frame.to_string()).await;
                        }
                    }
                    "input_audio_buffer.speech_started" => {
                        let _ = out.send(media::clear(sid.as_deref())).await;
                        let _ = to_model.send(send(json!({"type": "response.cancel"}))).await;
                    }
                    "response.function_call_arguments.done" if event.get("name").and_then(Value::as_str) == Some("send_to_chief") => {
                        let call_id = event.get("call_id").and_then(Value::as_str).unwrap_or_default().to_owned();
                        let request = event
                            .get("arguments")
                            .and_then(Value::as_str)
                            .and_then(|args| serde_json::from_str::<Value>(args).ok())
                            .and_then(|args| args.get("request").and_then(Value::as_str).map(str::to_owned))
                            .unwrap_or_default();
                        let (chief, tool_tx) = (Arc::clone(&chief), tool_tx.clone());
                        tokio::spawn(async move {
                            let answer = ask_chief(chief.as_ref(), request).await;
                            let _ = tool_tx.send(json!({"type": "conversation.item.create", "item": {
                                "type": "function_call_output", "call_id": call_id, "output": answer}})).await;
                        });
                    }
                    "error" => tracing::warn!(target: "chief_phone", "realtime error: {}", event.get("error").unwrap_or(&serde_json::Value::Null)),
                    _ => {}
                }
            }
            Some(output) = tool_rx.recv() => {
                let _ = to_model.send(send(output)).await;
                let _ = to_model.send(send(json!({"type": "response.create"}))).await;
            }
            () = tokio::time::sleep_until(deadline) => {
                let _ = out.send(media::hangup()).await;
                break Ended::MaxLength;
            }
        }
    };
    let _ = to_model.send(Message::Close(None)).await;
    reason
}

async fn connect(
    config: &RealtimeConfig,
) -> Result<tokio_tungstenite::WebSocketStream<tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>>> {
    cmux_mobile_link::install_crypto_provider();
    let mut request = config.url.as_str().into_client_request().context("realtime URL")?;
    request.headers_mut().insert("authorization", format!("Bearer {}", config.key).parse().context("key")?);
    request.headers_mut().insert("openai-beta", "realtime=v1".parse().context("header")?);
    let (socket, _) = cmux_egress::ws::connect_async(request, SITE).await.context("realtime connect")?;
    Ok(socket)
}

/// The Chief's whole answer to `request`, as words.
async fn ask_chief(chief: &dyn Chief, request: String) -> String {
    let mut replies = match chief.ask(request, "call").await {
        Ok(replies) => replies,
        Err(error) => return format!("Chief could not be reached: {error}"),
    };
    let mut answer = Vec::new();
    let collect = async {
        while let Some(reply) = replies.recv().await {
            answer.push(super::tts::plain_words(&reply));
        }
    };
    let finished = tokio::time::timeout(TOOL_WAIT, collect).await.is_ok();
    if answer.is_empty() {
        return "Chief is still working on it; the answer will be in the app.".to_owned();
    }
    let mut text = answer.join(" ");
    if !finished {
        text.push_str(" (Chief is still working; more will be in the app.)");
    }
    text
}

#[cfg(test)]
mod tests {
    use std::sync::Mutex;

    use super::*;
    use crate::chief_phone::call::tests::FakeChief;

    /// A local stand-in for the Realtime API: checks the session, asks the Chief once through
    /// the tool, says its answer back as audio, and reports a barge-in.
    #[tokio::test]
    async fn the_realtime_engine_speaks_ulaw_and_asks_the_chief_through_its_tool() {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = format!("ws://{}/v1/realtime", listener.local_addr().unwrap());
        let seen = Arc::new(Mutex::new(Vec::<Value>::new()));
        let server_seen = Arc::clone(&seen);
        let server = tokio::spawn(async move {
            let (tcp, _) = listener.accept().await.unwrap();
            let mut ws = tokio_tungstenite::accept_async(tcp).await.unwrap();
            let mut asked = false;
            while let Some(Ok(Message::Text(text))) = ws.next().await {
                let event: Value = serde_json::from_str(text.as_str()).unwrap();
                server_seen.lock().unwrap().push(event.clone());
                match event["type"].as_str().unwrap() {
                    "input_audio_buffer.append" if !asked => {
                        asked = true;
                        ws.send(Message::text(
                            json!({"type": "input_audio_buffer.speech_started"}).to_string(),
                        ))
                        .await
                        .unwrap();
                        ws.send(Message::text(
                            json!({"type": "response.function_call_arguments.done", "name": "send_to_chief",
                            "call_id": "call_1", "arguments": "{\"request\":\"is CI green\"}"})
                            .to_string(),
                        ))
                        .await
                        .unwrap();
                    }
                    "conversation.item.create" => {
                        ws.send(Message::text(
                            json!({"type": "response.audio.delta", "delta": "/w=="}).to_string(),
                        ))
                        .await
                        .unwrap();
                    }
                    _ => {}
                }
            }
        });
        let fake = Arc::new(FakeChief::default());
        fake.replies.lock().unwrap().push_back(vec!["**Yes**, all green.".into()]);
        let chief: Arc<dyn Chief> = fake.clone();
        let (carrier, incoming) = mpsc::channel(64);
        let (out, mut out_rx) = mpsc::channel(64);
        let config = RealtimeConfig {
            url,
            key: "test-key".into(),
            voice: "alloy".into(),
            max: Duration::from_secs(60),
        };
        let call = tokio::spawn(run(incoming, out, chief, config));
        carrier.send(r#"{"event":"start","start":{"streamSid":"MZ9"}}"#.into()).await.unwrap();
        carrier.send(media::media(Some("MZ9"), &[0xFF; 160])).await.unwrap();
        let clear: Value = serde_json::from_str(&out_rx.recv().await.unwrap()).unwrap();
        assert_eq!(clear, json!({"event": "clear", "streamSid": "MZ9"}));
        let audio: Value = serde_json::from_str(&out_rx.recv().await.unwrap()).unwrap();
        assert_eq!(audio, json!({"event": "media", "streamSid": "MZ9", "media": {"payload": "/w=="}}));
        carrier.send(r#"{"event":"stop"}"#.into()).await.unwrap();
        assert_eq!(call.await.unwrap(), Ended::CarrierStop);
        server.await.unwrap();

        let seen = seen.lock().unwrap().clone();
        assert_eq!(seen[0]["session"]["input_audio_format"], "g711_ulaw");
        assert_eq!(seen[0]["session"]["output_audio_format"], "g711_ulaw");
        assert_eq!(seen[0]["session"]["tools"][0]["name"], "send_to_chief");
        assert!(seen.iter().any(|e| e["type"] == "response.cancel"));
        let output = seen.iter().find(|e| e["type"] == "conversation.item.create").unwrap();
        assert_eq!(output["item"]["call_id"], "call_1");
        assert_eq!(output["item"]["output"], "Yes, all green.");
        assert_eq!(fake.asked.lock().unwrap().clone(), [("is CI green".to_owned(), "call")]);
    }
}
