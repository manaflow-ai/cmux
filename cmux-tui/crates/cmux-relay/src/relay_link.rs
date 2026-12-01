//! The phone link's relay join, served here (RFD 0164 B7 / CF3): the same
//! `GET /v1/relay/<session>?deviceId=<uuid>` the Cloudflare LinkRelay serves
//! (`cmux-next-ios/backend/src/link-relay.ts`), so a link whose Cloudflare relay cannot be
//! reached still comes up through ours (`cmux_mobile_link::own_relay`).
//!
//! Off by default: the route exists only with `--link-relay` (`CMUX_RELAY_LINK=1`). Two
//! devices share a session; each binary relay frame one sends goes to the other with its
//! peer id set to the sender's device id, as LinkRelay does. The relay sees only sealed
//! WireGuard datagrams. Text: `ping` is answered `pong`; a join is told
//! `{"type":"joined","peer":bool}` and the other device `{"type":"peer","online":bool}`.
//!
//! Admission: with an HMAC secret a join carries a link ticket ([`issue_link_ticket`], in
//! `x-cmux-relay-ticket`) binding the session, the device and an expiry; with none the relay
//! must be open (`--allow-open`, development). Who mints link tickets in production, with
//! Cloudflare down, is not decided here (the RFD's CF3 admission question).

use std::collections::HashMap;
use std::sync::atomic::Ordering;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use axum::extract::ws::{Message, WebSocket, WebSocketUpgrade};
use axum::extract::{Path, State};
use axum::http::header::{ORIGIN, RETRY_AFTER};
use axum::http::{HeaderMap, HeaderValue, StatusCode, Uri};
use axum::response::{IntoResponse, Response};
use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
use futures_util::{SinkExt, StreamExt};
use hmac::{Hmac, Mac};
use sha2::Sha256;
use tokio::sync::mpsc;
use uuid::Uuid;

use super::{Relay, UpgradedConnectionPermit};

/// The route (axum path syntax).
pub(super) const LINK_PATH: &str = "/v1/relay/{session}";
/// The subprotocol a link join asks for.
pub const LINK_SUBPROTOCOL: &str = "cmux-relay.v1";
/// The header a link ticket rides in (the one LinkRelay reads).
pub const LINK_TICKET_HEADER: &str = "x-cmux-relay-ticket";
/// A relay frame's header: version, kind, 16-byte peer id (`cmux_transport::relay_frame`).
const FRAME_HEADER: usize = 18;
const FRAME_VERSION: u8 = 1;
const FRAME_MAX_PAYLOAD: usize = 16 * 1024;
/// Frames queued to one device before newer ones are dropped (datagrams: lossy is right).
const OUTBOUND_FRAMES: usize = 512;
const TICKET_PREFIX: &str = "l1";
const TICKET_CONTEXT: &str = "cmux-link-relay-ticket-v1";

type HmacSha256 = Hmac<Sha256>;

/// The joined devices, by session.
#[derive(Default)]
pub(super) struct LinkSessions {
    sessions: std::sync::Mutex<HashMap<String, Vec<Member>>>,
}

struct Member {
    device: Uuid,
    id: u64,
    tx: mpsc::Sender<Message>,
}

/// A link ticket for `device` in `session`, good until `expires_unix` (seconds).
pub fn issue_link_ticket(secret: &[u8], session: &str, device: &str, expires_unix: u64) -> String {
    let signature = mac(secret, session, device, expires_unix)
        .map(|mac| URL_SAFE_NO_PAD.encode(mac.finalize().into_bytes()))
        .unwrap_or_default();
    format!("{TICKET_PREFIX}.{expires_unix}.{signature}")
}

fn mac(secret: &[u8], session: &str, device: &str, expires_unix: u64) -> Option<HmacSha256> {
    let mut mac = <HmacSha256 as Mac>::new_from_slice(secret).ok()?;
    mac.update(format!("{TICKET_CONTEXT}\n{session}\n{device}\n{expires_unix}").as_bytes());
    Some(mac)
}

fn verify_link_ticket(
    secret: &[u8],
    ticket: &str,
    session: &str,
    device: &str,
    now_unix: u64,
) -> bool {
    let mut fields = ticket.split('.');
    let (Some(TICKET_PREFIX), Some(expiry), Some(signature), None) =
        (fields.next(), fields.next(), fields.next(), fields.next())
    else {
        return false;
    };
    let (Ok(expiry), Ok(signature)) = (expiry.parse::<u64>(), URL_SAFE_NO_PAD.decode(signature))
    else {
        return false;
    };
    expiry > now_unix
        && mac(secret, session, device, expiry)
            .is_some_and(|mac| mac.verify_slice(&signature).is_ok())
}

fn id_ok(text: &str) -> bool {
    !text.is_empty() && text.len() <= 64 && text.bytes().all(|b| b.is_ascii_hexdigit() || b == b'-')
}

fn refuse(status: StatusCode, code: &str) -> Response {
    (status, axum::Json(serde_json::json!({ "type": "error", "code": code }))).into_response()
}

impl Relay {
    pub(super) async fn link_handler(
        State(relay): State<Self>,
        Path(session): Path<String>,
        uri: Uri,
        headers: HeaderMap,
        upgrade: WebSocketUpgrade,
    ) -> Response {
        if headers.contains_key(ORIGIN) {
            return StatusCode::FORBIDDEN.into_response();
        }
        let device = uri
            .query()
            .unwrap_or_default()
            .split('&')
            .find_map(|pair| pair.strip_prefix("deviceId="))
            .unwrap_or_default()
            .to_owned();
        let device_id =
            if id_ok(&session) && id_ok(&device) { Uuid::parse_str(&device).ok() } else { None };
        let Some(device_id) = device_id else {
            return refuse(StatusCode::BAD_REQUEST, "bad_request");
        };
        if let Some(secret) = relay.inner.config.ticket_secret.as_deref() {
            let ticket = headers
                .get(LINK_TICKET_HEADER)
                .and_then(|value| value.to_str().ok())
                .unwrap_or_default();
            let now =
                SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |since| since.as_secs());
            if !verify_link_ticket(secret, ticket, &session, &device, now) {
                return refuse(StatusCode::FORBIDDEN, "ticket_required");
            }
        } else if !relay.inner.config.allow_open {
            return refuse(StatusCode::FORBIDDEN, "ticket_required");
        }
        if !relay.inner.link.has_room(&session, device_id, relay.inner.config.max_slots) {
            return refuse(StatusCode::CONFLICT, "session_full");
        }
        let Some(permit) = relay.try_admit_upgraded_socket() else {
            let mut response = refuse(StatusCode::SERVICE_UNAVAILABLE, "relay_busy");
            response.headers_mut().insert(RETRY_AFTER, HeaderValue::from_static("1"));
            return response;
        };
        let maximum = FRAME_HEADER + FRAME_MAX_PAYLOAD;
        upgrade
            .protocols([LINK_SUBPROTOCOL])
            .max_message_size(maximum)
            .max_frame_size(maximum)
            .on_upgrade(move |socket| async move {
                relay.serve_link(socket, session, device_id, permit).await
            })
            .into_response()
    }

    async fn serve_link(
        &self,
        socket: WebSocket,
        session: String,
        device: Uuid,
        _permit: UpgradedConnectionPermit,
    ) {
        let (mut writer, mut reader) = socket.split();
        let (tx, mut rx) = mpsc::channel::<Message>(OUTBOUND_FRAMES);
        let id = self.inner.next_connection_id.fetch_add(1, Ordering::Relaxed);
        // The writer runs beside the reader in this task: it ends once every sender is gone
        // (the reader's, and the session's after `leave`).
        let writing = async move {
            while let Some(message) = rx.recv().await {
                if writer.send(message).await.is_err() {
                    break;
                }
            }
            let _ = writer.close().await;
        };
        self.inner.link.join(&session, Member { device, id, tx: tx.clone() });
        let idle = self.inner.config.idle_timeout.max(Duration::from_secs(1));
        let reading = async move {
            while let Ok(Some(Ok(message))) = tokio::time::timeout(idle, reader.next()).await {
                match message {
                    Message::Binary(bytes) => {
                        if bytes.len() < FRAME_HEADER
                            || bytes.len() > FRAME_HEADER + FRAME_MAX_PAYLOAD
                            || bytes.first() != Some(&FRAME_VERSION)
                        {
                            continue;
                        }
                        let mut frame = bytes.to_vec();
                        if let Some(peer) = frame.get_mut(2..FRAME_HEADER) {
                            peer.copy_from_slice(device.as_bytes());
                        }
                        self.inner.link.forward(&session, id, &Message::Binary(frame.into()));
                    }
                    Message::Text(text) if text.as_str() == "ping" => {
                        let _ = tx.try_send(Message::Text("pong".into()));
                    }
                    Message::Close(_) => break,
                    _ => {}
                }
            }
            self.inner.link.leave(&session, id);
            drop(tx);
        };
        tokio::join!(writing, reading);
    }
}

impl LinkSessions {
    /// Whether `device` may join `session`: a slot for a second device, or its own old one
    /// (a rejoin replaces it), and room for a new session.
    fn has_room(&self, session: &str, device: Uuid, max_sessions: usize) -> bool {
        let Ok(sessions) = self.sessions.lock() else { return false };
        match sessions.get(session) {
            Some(members) => members.iter().filter(|member| member.device != device).count() < 2,
            None => sessions.len() < max_sessions,
        }
    }

    fn join(&self, session: &str, member: Member) {
        let Ok(mut sessions) = self.sessions.lock() else { return };
        let members = sessions.entry(session.to_owned()).or_default();
        // A rejoin replaces the device's old socket (dropping its sender ends its writer).
        members.retain(|old| old.device != member.device);
        let peer = members.iter().any(|other| other.device != member.device);
        let joined = format!(r#"{{"type":"joined","peer":{peer}}}"#);
        let _ = member.tx.try_send(Message::Text(joined.into()));
        for other in members.iter() {
            let _ = other.tx.try_send(Message::Text(r#"{"type":"peer","online":true}"#.into()));
        }
        members.push(member);
    }

    fn forward(&self, session: &str, from: u64, message: &Message) {
        let Ok(sessions) = self.sessions.lock() else { return };
        for member in sessions.get(session).into_iter().flatten().filter(|member| member.id != from)
        {
            let _ = member.tx.try_send(message.clone());
        }
    }

    fn leave(&self, session: &str, id: u64) {
        let Ok(mut sessions) = self.sessions.lock() else { return };
        let Some(members) = sessions.get_mut(session) else { return };
        let before = members.len();
        members.retain(|member| member.id != id);
        if members.len() == before {
            return;
        }
        for other in members.iter() {
            let _ = other.tx.try_send(Message::Text(r#"{"type":"peer","online":false}"#.into()));
        }
        if members.is_empty() {
            sessions.remove(session);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_link_ticket_binds_session_device_and_expiry() {
        let secret = [7_u8; 32];
        let ticket = issue_link_ticket(&secret, "abc-1", "dev-1", 100);
        assert!(verify_link_ticket(&secret, &ticket, "abc-1", "dev-1", 99));
        assert!(!verify_link_ticket(&secret, &ticket, "abc-1", "dev-1", 100), "expired");
        assert!(!verify_link_ticket(&secret, &ticket, "abc-2", "dev-1", 99), "another session");
        assert!(!verify_link_ticket(&secret, &ticket, "abc-1", "dev-2", 99), "another device");
        assert!(!verify_link_ticket(&[8_u8; 32], &ticket, "abc-1", "dev-1", 99), "another secret");
        assert!(!verify_link_ticket(&secret, "", "abc-1", "dev-1", 99));
    }
}
