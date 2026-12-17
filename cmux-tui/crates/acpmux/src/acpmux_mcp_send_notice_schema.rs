use super::*;

/// The `notice` argument's schema.
pub(super) fn notice_schema(description: &str) -> Value {
    json!({
        "type": "object",
        "description": description,
        "properties": {
            "sender": {"type": "string", "description": "A tool or role, at most 64 characters (default: this session)."},
            "host": {"type": "string"},
            "severity": {"type": "string", "enum": crate::prompt_provenance::NOTICE_SEVERITIES},
            "title": {"type": "string", "description": "One line, at most 200 characters."},
            "condition": {"type": "string", "description": "Stable cause key shared by repeated notices."},
            "links": {
                "type": "array",
                "maxItems": crate::prompt_provenance::MAX_NOTICE_LINKS,
                "items": {
                    "type": "object",
                    "properties": {"url": {"type": "string", "description": "https only."}, "label": {"type": "string"}},
                    "required": ["url"]
                }
            }
        },
        "required": ["severity", "title"]
    })
}
