//! Record the person's prompt and the provenance of pasted and typed text.

use super::*;

/// The person's text of a prompt: its text blocks, without the hidden context acpmux added
/// (`prompt_context.rs`).
pub(crate) fn prompt_text(blocks: &[Value]) -> String {
    prompt_text_parts(blocks).0
}

/// The text `prompt_text` records of `blocks`, and the `{start, end}` range of each text
/// block the composer marked pasted (`_meta.cmux.pasted`) in it, in UTF-16 code units so a
/// client's `text.slice(start, end)` reads the paste. Both come from this one walk, so the
/// ranges always match the text.
pub(crate) fn prompt_text_parts(blocks: &[Value]) -> (String, Vec<Value>) {
    let (mut text, mut units, mut pasted) = (String::new(), 0usize, Vec::new());
    let parts = blocks
        .iter()
        .filter(|b| !crate::prompt_context::is_context(b))
        .filter_map(|b| b.get("text").and_then(Value::as_str).map(|t| (b, t)));
    for (i, (block, part)) in parts.enumerate() {
        if i > 0 {
            text.push('\n');
            units += 1;
        }
        let start = units;
        text.push_str(part);
        units += part.encode_utf16().count();
        if block.pointer("/_meta/cmux/pasted").and_then(Value::as_bool) == Some(true) {
            let mut range = serde_json::Map::new();
            range.insert("start".into(), json!(start));
            range.insert("end".into(), json!(units));
            // A paste that reads as another agent's output names it (`agent_text.rs`), so a
            // client draws it as that agent's, never as the person's words.
            let found = crate::agent_text::detect(part);
            if found.agent() {
                range.insert("agent".into(), agent_mark(&found));
            }
            pasted.push(Value::Object(range));
        }
    }
    (text, pasted)
}

/// `{from?, signals}`: what [`crate::agent_text::detect`] found, as a record names it.
fn agent_mark(found: &crate::agent_text::Detected) -> Value {
    let mut mark = serde_json::Map::new();
    mark.insert("signals".into(), json!(found.signals));
    if let Some(from) = &found.from {
        mark.insert("from".into(), json!(from));
    }
    Value::Object(mark)
}

/// `agentText` of a prompt record: what reads as another agent's output in the typed (unmarked)
/// text of `blocks`, the first block that does; `None` when none does. The text itself is the
/// person's to say: a client notes it beside their bubble, never as their words alone.
fn typed_agent_text(blocks: &[Value]) -> Option<Value> {
    blocks
        .iter()
        .filter(|b| !crate::prompt_context::is_context(b))
        .filter(|b| b.pointer("/_meta/cmux/pasted").and_then(Value::as_bool) != Some(true))
        .filter_map(|b| b.get("text").and_then(Value::as_str))
        .map(crate::agent_text::detect)
        .find(crate::agent_text::Detected::agent)
        .map(|found| agent_mark(&found))
}

/// Adds `pasted` (the ranges of `blocks`' pasted text, `prompt_text_parts`) to the prompt
/// record `msg`, whose `text` is `prompt_text(blocks)`, and `agentText` when its typed text
/// reads as another agent's output (`typed_agent_text`); none when nothing was pasted, or
/// when `msg` records some other text the ranges would not fit.
pub(crate) fn mark_pasted(msg: &mut Value, blocks: &[Value]) {
    let (text, pasted) = prompt_text_parts(blocks);
    if msg.get("text").and_then(Value::as_str) != Some(text.as_str()) {
        return;
    }
    if !pasted.is_empty() {
        msg["pasted"] = Value::Array(pasted);
    }
    // Only the person's own prompt: another agent's carries its sender (an agent kind of
    // `_meta.provenance`, `fromAgent`). A client draws `agentText` only on the person's bubble.
    // A person's own prompt with provenance (`person_message`, multiplayer) is still theirs.
    // A prompt the daemon made from no person (an unverified client's, a suggested task's
    // result, a fan-in or inbox digest) already names where it came from: no note either.
    let provenance = msg.pointer("/_meta/provenance");
    let synthetic =
        provenance.and_then(|p| p.get("kind")).and_then(Value::as_str).is_some_and(|kind| {
            [
                crate::prompt_provenance::UNVERIFIED_KIND,
                "offer_result",
                crate::hub::digest::DIGEST_KIND,
                crate::hub::digest::inbox_digest::KIND,
            ]
            .contains(&kind)
        });
    let agents = synthetic || crate::hub::digest::agent_sender(provenance, None).is_some();
    if !agents
        && msg.get("fromAgent").is_none()
        && let Some(agent) = typed_agent_text(blocks)
    {
        msg["agentText"] = agent;
    }
}
