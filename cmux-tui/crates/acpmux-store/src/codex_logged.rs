use serde_json::Value;

/// The copy of an app-server line the session log keeps: [`redact`]ed, and a resumed or read
/// thread's history (`result.thread.turns`) left out as its count (`turnsOmitted`). A
/// `thread/resume` answer holds the whole thread, up to 1.6 MB a line, and the same history is
/// logged as the resume's replayed updates: a long Codex chat's log grew by it on every resume,
/// and every read back over the log's raw lines walked those bytes.
pub fn logged(raw: &Value) -> Value {
    let turns = raw.pointer("/result/thread/turns").and_then(Value::as_array).map_or(0, Vec::len);
    if turns == 0 {
        return redact(raw);
    }
    let mut stub = raw.clone();
    if let Some(thread) = stub.pointer_mut("/result/thread").and_then(Value::as_object_mut) {
        thread.remove("turns");
        thread.insert("turnsOmitted".into(), Value::from(turns));
    }
    redact(&stub)
}

/// Redact credentials before a Codex wire value reaches the session log or
/// viewer. The original value is still sent to Codex; only the tap copy is
/// scrubbed. This covers both JSON field spellings and JWT-shaped strings.
pub fn redact(raw: &Value) -> Value {
    match raw {
        Value::Object(object) => Value::Object(
            object
                .iter()
                .map(|(key, value)| {
                    let lower = key.to_ascii_lowercase();
                    let secret = matches!(
                        lower.as_str(),
                        "accesstoken"
                            | "refreshtoken"
                            | "idtoken"
                            | "authorization"
                            | "apikey"
                            | "api_key"
                            | "clientsecret"
                            | "client_secret"
                    );
                    (
                        key.clone(),
                        if secret { Value::String("[REDACTED]".into()) } else { redact(value) },
                    )
                })
                .collect(),
        ),
        Value::Array(values) => Value::Array(values.iter().map(redact).collect()),
        Value::String(value)
            if value.starts_with("eyJ")
                && value.split('.').all(|part| !part.is_empty())
                && value.matches('.').count() == 2 =>
        {
            Value::String("[REDACTED]".into())
        }
        other => other.clone(),
    }
}

