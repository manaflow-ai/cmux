//! Part of `Hub`; see `hub/mod.rs`. A chat that closes with its goal still running tells who
//! waits on it, once: one `cmux.chat.died/v1` notice with cause `closed_undone`
//! (docs/design/autocloud-lane-start.md, "The death notice").
//!
//! - Sent from the close (`turns/close.rs`), after its close record is written and before the
//!   lane link is retired, when the chat's goal is acpmux's own (`generic_goal.rs`, set through
//!   `goal_set`) and still `running`. A purge (the chat is gone, nothing to revive) and a chat an
//!   import replaces (it did not end) send nothing.
//! - It goes to the chat's owner, the session that started it: the lane link's parent, else the
//!   meta's parent link (`lane_fanout::parent_of`: lineage, sub-session starter, creating
//!   agent), walked up past closed parents as an exit record is (`exit_notify.rs`); and to the
//!   goal's readback address (`goal.extra.readback`) when it names one. A target that closed the
//!   chat itself is not told: it knows.
//! - Each target gets it as one hub-set notice prompt whose id is `chat-died-<id>-<turns>`, the
//!   same for every try, so a retry never doubles it and one close sends it at most once.
//! - The platform's causes (`start_failed`, `machine_deleted`, `machine_unreachable`) come from
//!   cmux-platform's watcher, not from here.

use super::*;

/// The notice's schema.
pub(crate) const SCHEMA: &str = "cmux.chat.died/v1";
/// The cause this daemon sends: the chat closed with its goal still running.
pub(crate) const CLOSED_UNDONE: &str = "closed_undone";
/// The goal field naming where its result is read back.
pub(crate) const READBACK: &str = "readback";
/// Who the notice comes from.
const SENDER: &str = "acpmux";
/// The most of its last turn's text the notice quotes.
const LAST_CHARS: usize = 80;

/// Whether closing chat `m` owes a `closed_undone` notice: its goal is acpmux's own and running.
pub(crate) fn owes_notice(m: &SessionMeta) -> bool {
    m.goal
        .as_ref()
        .is_some_and(|g| crate::generic_goal::is_generic(g) && g.lifecycle() == "running")
}

/// The chat's address, `cmux://agent/<harness>/<id>`.
pub(crate) fn address(m: &SessionMeta) -> String {
    let harness = m.family.as_deref().filter(|f| !f.is_empty()).unwrap_or(&m.harness);
    format!("cmux://agent/{harness}/{}", m.id)
}

/// Where the notice of chat `m` goes, first hop of each: its owner (`link_parent`, the lane
/// link's, else its meta's parent link), then its goal's readback address; no repeats, not itself.
pub(crate) fn targets(m: &SessionMeta, link_parent: Option<String>) -> Vec<String> {
    let owner = link_parent.or_else(|| crate::hub::lane_fanout::parent_of(m));
    let readback = m
        .goal
        .as_ref()
        .and_then(|g| g.extra.get(READBACK))
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_owned);
    let mut out: Vec<String> = vec![];
    for t in [owner, readback].into_iter().flatten() {
        if t != m.id && !out.contains(&t) {
            out.push(t);
        }
    }
    out
}

/// The notice's body (design doc): `NAME (ADDR) died: CAUSE`, then the topic and last turn, then
/// the command that revives it.
pub(crate) fn body(m: &SessionMeta, cause: &str) -> String {
    let addr = address(m);
    let name = if m.name.is_empty() { m.id.as_str() } else { m.name.as_str() };
    let mut facts: Vec<String> = vec![];
    if let Some(topic) = m.tags.get("topic").map(|t| t.value.trim()).filter(|t| !t.is_empty()) {
        facts.push(format!("topic {topic}"));
    }
    let at = i64::try_from(m.updated_at)
        .ok()
        .and_then(chrono::DateTime::from_timestamp_millis)
        .map(|t| t.format("%H:%MZ").to_string());
    let last = m
        .preview
        .as_deref()
        .or(m.last_prompt.as_deref())
        .map(|s| s.split_whitespace().collect::<Vec<_>>().join(" "))
        .filter(|s| !s.is_empty())
        .map(|s| {
            if s.chars().count() > LAST_CHARS {
                format!("{}…", s.chars().take(LAST_CHARS).collect::<String>())
            } else {
                s
            }
        });
    match (at, last) {
        (Some(at), Some(last)) => facts.push(format!("last turn {at} \"{last}\"")),
        (Some(at), None) => facts.push(format!("last turn {at}")),
        (None, Some(last)) => facts.push(format!("last turn \"{last}\"")),
        (None, None) => {}
    }
    if let Some(goal) = m.goal.as_ref().map(|g| g.objective.trim()).filter(|o| !o.is_empty()) {
        facts.push(format!("goal \"{goal}\""));
    }
    let mut out = format!("{SCHEMA}  {name} ({addr}) died: {cause}\n");
    if !facts.is_empty() {
        out.push_str(&facts.join(" · "));
        out.push('\n');
    }
    out.push_str(&format!("next: cmux chat revive {addr}"));
    out
}

/// The notice's prompt id: the same for every try of one close.
pub(crate) fn prompt_id(m: &SessionMeta) -> String {
    format!("chat-died-{}-{}", m.id, m.turn_count)
}

impl Hub {
    /// Captures the `closed_undone` notice of `session`, closed by `closer` (its session, when an
    /// agent closed it), and sends it in the background (module docs). Call before `lane_retire`.
    pub(in crate::hub) fn chat_died_soon(&self, session: &Arc<Session>, closer: Option<String>) {
        if session.replaced.load(Ordering::SeqCst) || session.purging.load(Ordering::SeqCst) {
            return;
        }
        let meta = session.meta();
        if !owes_notice(&meta) {
            return;
        }
        let Some(hub) = self.hub_ref.get().and_then(std::sync::Weak::upgrade) else { return };
        let link_parent = self.lane_links(|links| links.get(&session.id).map(|l| l.parent.clone()));
        let targets = targets(&meta, link_parent);
        if targets.is_empty() {
            tracing::info!(session = %session.id, "chat died undone: no owner to tell");
            return;
        }
        let text = body(&meta, CLOSED_UNDONE);
        let id = prompt_id(&meta);
        let from = meta.id.clone();
        self.scope.spawn_until_cancelled("chat-died", async move {
            let mut told: Vec<String> = vec![];
            for first in targets {
                let to = match hub.exit_route(&from, &first) {
                    Ok(r) => r.to,
                    Err(why) => {
                        tracing::info!(session = %from, to = %first, "chat died: not sent: {why}");
                        continue;
                    }
                };
                if told.contains(&to.id) || closer.as_deref() == Some(to.id.as_str()) {
                    continue;
                }
                told.push(to.id.clone());
                let notice = json!({"sender": SENDER, "severity": "warning", "schema": SCHEMA,
                    "cause": CLOSED_UNDONE, "title": format!("Chat {from} died: {CLOSED_UNDONE}")});
                let opts = PromptOptions {
                    prompt_id: Some(format!("{id}-{}", to.id)),
                    resend: true,
                    provenance: Some(crate::prompt_provenance::notice(&notice, &to.id)),
                    agent: Some(SENDER.to_owned()),
                    class: Some(crate::prompt_class::PromptClass::Block),
                    ..PromptOptions::default()
                };
                let blocks = vec![json!({"type": "text",
                    "text": crate::prompt_provenance::notice_text(&notice, &text)})];
                tracing::warn!(session = %from, to = %to.id, "chat died undone: told");
                if let Err(e) = hub.prompt_with(&to, blocks, SENDER, true, opts).await
                    && e.data.as_ref().is_none_or(|d| d["held"] != true)
                {
                    tracing::warn!(to = %to.id, "chat died notice refused: {}", e.message);
                }
            }
        });
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "chat_died_tests.rs"]
mod tests;
