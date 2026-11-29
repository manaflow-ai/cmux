//! Part of `Hub`; see `hub/mod.rs`. No send vanishes (Leo, 2026-11-24: "well clearly we need to
//! have better listeners/scheduling to make sure those messages are recievable";
//! plans/cmux-next/message-delivery-successors.md): a delivery the outbox kept that ends failed
//! (its retries ran out, it expired, the peer or the mesh hub refused it for good) bounces.
//!
//! - Its line goes into `dead-letters.jsonl` beside `outbox.json` (`~/.acpmux/`), which NOW and
//!   the fleet's tooling read: `{ts, deliveryId, target, sender, reason, text}`.
//! - Its sending session here gets a waking notice (`[notice from acpmux, warn] ...`) naming the
//!   target, the reason and the delivery, once (its prompt id is `bounce-<delivery>`).
//!
//! The outbox reports every change into `failed` (`OutboxState::change`) on a channel this
//! module drains ([`Hub::start_bounces`]), so every path that fails a delivery bounces it.

use super::outbox::Delivery;
use super::*;
use cmux_json::JsonSet as _;

/// The file's name beside `outbox.json`.
pub(crate) const FILE: &str = "dead-letters.jsonl";
/// The most of the message's text a dead letter and its bounce carry.
const TEXT_CHARS: usize = 400;
/// The prompt id prefix of a bounce notice.
pub(crate) const PROMPT_PREFIX: &str = "bounce-";

/// The message's text, at most [`TEXT_CHARS`].
fn text_of(d: &Delivery) -> String {
    let text: String = d
        .request
        .get("prompt")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(|b| b.get("text").and_then(Value::as_str))
        .collect::<Vec<_>>()
        .join("\n");
    let mut out: String = text.chars().take(TEXT_CHARS).collect();
    if text.chars().count() > TEXT_CHARS {
        out.push('…');
    }
    out
}

/// The dead letter's line for `d`.
pub(crate) fn line(d: &Delivery) -> Value {
    json!({
        "ts": crate::store::now_ms(),
        "deliveryId": d.id,
        "target": d.target,
        "sender": d.caller,
        "reason": d.error.clone().unwrap_or_else(|| "failed".into()),
        "text": text_of(d),
    })
}

/// Appends `line` to `path`, created private.
fn append(path: &std::path::Path, line: &Value) -> std::io::Result<()> {
    use std::io::Write as _;
    let mut file =
        crate::home_fs::OpenOptions::new().create(true).append(true).mode(0o600).open(path)?;
    let mut bytes = serde_json::to_vec(line).map_err(std::io::Error::other)?;
    bytes.push(b'\n');
    file.write_all(&bytes)
}

/// The hub fields a refused post asked for its recipient by, as words: `session id X on host H`.
pub(crate) fn asked_as(to: &crate::mesh::Target) -> String {
    let fields = [
        to.team_address.as_ref().map(|a| format!("team address `{a}`")),
        to.session_id.as_ref().map(|id| format!("session id `{id}`")),
        to.name.as_ref().map(|name| format!("name `{name}`")),
        to.host.as_ref().map(|host| format!("on host `{host}`")),
    ];
    fields.into_iter().flatten().collect::<Vec<_>>().join(" ")
}

/// What a bounce tells its sender to do next. A `mesh.unknown_recipient` says only that the hub
/// matched no live session to the fields it was asked by; it is no proof the session is gone. So
/// the notice says which fields those were and what this daemon's own lists (its peers' rows, the
/// hub's book it last read) show for the target:
///
/// - listed under another address: an address form the hub did not resolve, never an ownership
///   change, and the notice names the address that is listed. "Find who holds it now" there
///   loops: `acpmux ls` already showed it running (2026-11-29, leo-relay's two bounces to
///   lane-host-b's session, by its bare id and by an inbox's `NAME (label: NAME)`);
/// - listed under the same address: the lists and the hub disagree (a heartbeat behind);
/// - listed nowhere: it may have stopped, moved or been renamed, and finding it is the step.
///
/// Any other failure keeps the advice it had.
pub(crate) fn advice(
    reason: &str,
    target: &str,
    asked: Option<&crate::mesh::Target>,
    listed: Option<&str>,
) -> String {
    if !reason.contains("unknown_recipient") {
        return "Find who holds it now (`acpmux ls`, `acpmux role ls`) and send it again.".into();
    }
    let tried = asked.map(asked_as).filter(|t| !t.is_empty());
    let tried = tried.map(|t| format!(" when asked by {t}")).unwrap_or_default();
    let head = format!("The mesh hub matched no live session to `{target}`{tried}");
    match listed {
        Some(listed) if listed != target => format!(
            "{head}, but this daemon lists it live as `{listed}`: the address form did not \
             resolve, nothing moved. Send it again to `{listed}`."
        ),
        Some(listed) => format!(
            "{head}, though this daemon still lists `{listed}` live: the hub's book may be a \
             heartbeat behind. Check it (`acpmux resolve {listed}`) and send it again."
        ),
        None => format!(
            "{head}, and this daemon's lists (its peers' and the hub's book) show none by it \
             either: it may have stopped, moved or been renamed. Find it (`acpmux ls`, \
             `acpmux role ls`, `acpmux resolve`) and send it again."
        ),
    }
}

impl Hub {
    /// The `HOST/ID` this daemon's lists give `target` (an inbox's shown name read as the
    /// address it decorates): a peer's row, else the one hub-book row that names it by id,
    /// `HOST/ID`, name or handle. None when neither lists it.
    pub(crate) fn listed_as(&self, target: &str) -> Option<String> {
        let key = super::inbox::address_of_shown(target).unwrap_or(target);
        if let Some((peer, id, _)) = self.resolve_remote(key) {
            return Some(format!("{}/{id}", peer.name));
        }
        let id = self.mesh_book_resolve(key)?;
        Some(format!("{}/{id}", self.mesh_book_host(&id)?))
    }

    /// Drains the outbox's failures: each one is a dead letter and a bounce to its sender. Once
    /// per hub; a second call does nothing.
    pub fn start_bounces(self: &Arc<Self>) {
        let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel::<Delivery>();
        if !self.outbox.on_failed(tx) {
            return;
        }
        static SCOPE: std::sync::OnceLock<cmux_scope::Scope> = std::sync::OnceLock::new();
        let scope = SCOPE.get_or_init(|| cmux_scope::Scope::new("outbox bounces"));
        let hub = Arc::downgrade(self);
        let _task = scope.spawn_named("outbox bounces", async move {
            while let Some(d) = rx.recv().await {
                let Some(hub) = hub.upgrade() else { return };
                hub.bounce(&d).await;
            }
        });
    }

    /// `d` failed: its dead letter, and the notice to the session that sent it.
    pub(crate) async fn bounce(self: &Arc<Self>, d: &Delivery) {
        let entry = line(d);
        let kept = self.outbox.dead_letters_path();
        let kept_in = kept.as_ref().map_or_else(|| FILE.to_owned(), |p| p.display().to_string());
        if let Some(path) = kept {
            let entry = entry.clone();
            let wrote = tokio::task::spawn_blocking(move || append(&path, &entry)).await;
            if let Ok(Err(e)) | Err(e) = wrote.map_err(std::io::Error::other) {
                tracing::warn!(delivery = %d.id, "a dead letter was not written: {e}");
            }
        }
        let reason = entry.get("reason").and_then(Value::as_str).unwrap_or("failed");
        tracing::warn!(delivery = %d.id, target = %d.target, reason, "bounced");
        let Some(session) = d.caller.as_deref().and_then(|c| self.session_get(c)) else { return };
        let notice = json!({
            "sender": "acpmux",
            "severity": "warn",
            "title": format!("your message to {} was not delivered", d.target),
        });
        let listed = self.listed_as(&d.target);
        let asked = d.relay_post.as_ref().map(|post| &post.to);
        let body = format!(
            "[bounce] to {} failed: {reason}\ndelivery {} (in {kept_in}). {}\n---\n{}",
            d.target,
            d.id,
            advice(reason, &d.target, asked, listed.as_deref()),
            entry.get("text").and_then(Value::as_str).unwrap_or_default(),
        );
        let text = crate::prompt_provenance::notice_text(&notice, &body);
        let mut provenance = crate::prompt_provenance::notice(&notice, &session.id);
        provenance.set("bounceOf", json!(d.id));
        let opts = PromptOptions {
            prompt_id: Some(format!("{PROMPT_PREFIX}{}", d.id)),
            resend: true,
            provenance: Some(provenance),
            agent: Some("acpmux".to_owned()),
            class: Some(crate::prompt_class::PromptClass::Result),
            ..PromptOptions::default()
        };
        let blocks = vec![json!({"type": "text", "text": text})];
        if let Err(e) = self.prompt_with(&session, blocks, "acpmux", true, opts).await
            && e.data.as_ref().is_none_or(|d| d["held"] != true)
        {
            tracing::warn!(session = %session.id, delivery = %d.id, "a bounce: {}", e.message);
        }
    }
}

#[cfg(test)]
#[path = "dead_letters_tests.rs"]
mod tests;
