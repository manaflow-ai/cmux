//! Side-chat policy, model selection and transcript limits.
use super::*;

/// A side session's policy: approve-reads, never wider than its chat's.
pub(super) fn side_policy(chat: PermissionPolicy, inline: bool) -> PermissionPolicy {
    if inline {
        // Inline fallbacks have no pane to answer a permission card. Read-only
        // questions must therefore allow reads automatically, while DenyAll
        // remains a deliberate refusal from the parent chat.
        return if matches!(chat, PermissionPolicy::DenyAll | PermissionPolicy::Review) {
            chat
        } else {
            PermissionPolicy::ApproveReads
        };
    }
    match chat {
        PermissionPolicy::Ask | PermissionPolicy::DenyAll | PermissionPolicy::Review => chat,
        _ => PermissionPolicy::ApproveReads,
    }
}

/// Whether the session lists `mode` among its ACP modes.
pub(super) fn offers_mode(meta: &SessionMeta, mode: &str) -> bool {
    meta.modes
        .as_ref()
        .and_then(|m| m.get("availableModes"))
        .and_then(Value::as_array)
        .is_some_and(|a| a.iter().any(|m| m.get("id").and_then(Value::as_str) == Some(mode)))
}

/// Whether the session's `mode` config option offers `mode`.
pub(super) fn offers_mode_option(meta: &SessionMeta, mode: &str) -> bool {
    meta.config_options.as_deref().and_then(Value::as_array).is_some_and(|a| {
        a.iter().filter(|o| o.get("id").and_then(Value::as_str) == Some("mode")).any(|o| {
            o.get("options").and_then(Value::as_array).is_some_and(|opts| {
                opts.iter().any(|v| v.get("value").and_then(Value::as_str) == Some(mode))
            })
        })
    })
}

/// The smallest, fastest model the session's harness advertises (by the
/// words in `SMALL_MODEL_WORDS`, in its own order), else None.
pub(super) fn smallest_model(meta: &SessionMeta) -> Option<String> {
    let mut models: Vec<(String, String)> = Vec::new();
    if let Some(list) =
        meta.models.as_ref().and_then(|m| m.get("availableModels")).and_then(Value::as_array)
    {
        for m in list {
            if let Some(id) = m.get("modelId").and_then(Value::as_str) {
                let name = m.get("name").and_then(Value::as_str).unwrap_or(id);
                models.push((id.to_owned(), name.to_lowercase()));
            }
        }
    }
    if let Some(opts) = meta.config_options.as_deref().and_then(Value::as_array) {
        for o in opts.iter().filter(|o| o.get("id").and_then(Value::as_str) == Some("model")) {
            for v in o.get("options").and_then(Value::as_array).into_iter().flatten() {
                if let Some(id) = v.get("value").and_then(Value::as_str) {
                    let name = v.get("name").and_then(Value::as_str).unwrap_or(id);
                    models.push((id.to_owned(), name.to_lowercase()));
                }
            }
        }
    }
    SMALL_MODEL_WORDS.iter().find_map(|word| {
        models
            .iter()
            .find(|(id, name)| id.to_lowercase().contains(word) || name.contains(word))
            .map(|(id, _)| id.clone())
    })
}

/// `text` with every closing tag of the context wrapper made inert, in any
/// case and with whitespace around the slash or before `>`
/// (`</CMUX-btw-context >`), so the chat's text never ends the wrapper. The
/// slash becomes `\/`.
pub(super) fn neutralize_close(text: &str) -> String {
    const NAME: &str = "cmux-btw-context";
    let mut out = String::with_capacity(text.len());
    let mut rest = text;
    while let Some(at) = rest.find('<') {
        out.push_str(&rest[..=at]);
        rest = &rest[at + 1..];
        let after_open = rest.trim_start();
        let Some(after_slash) = after_open.strip_prefix('/') else { continue };
        let name = after_slash.trim_start();
        if name.get(..NAME.len()).is_some_and(|n| n.eq_ignore_ascii_case(NAME)) {
            out.push_str(&rest[..rest.len() - after_open.len()]);
            out.push_str("\\/");
            rest = after_slash;
        }
    }
    out.push_str(rest);
    out
}

/// The newest `max` bytes of `text` (whole characters), and whether it was cut.
pub(super) fn newest(text: &str, max: usize) -> (bool, &str) {
    if text.len() <= max {
        return (false, text);
    }
    let mut start = text.len() - max;
    while !text.is_char_boundary(start) {
        start += 1;
    }
    (true, &text[start..])
}
