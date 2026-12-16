//! The phone method registry served by hostd's `api` service.
//!
//! `phone-api.json` is the registry profile. The service keeps the historical
//! `list`, `describe` and `llms` operation names for one deprecation window and
//! also accepts the RFD 0243 `api.*` names.

use serde_json::{Value, json};

use cmux_mobile_api::lower::LinkService;

/// Capability advertised by `version` when this service is available.
pub const CAPABILITY: &str = "api-describe-v1";
/// Envelope used by the RFD 0243 operation aliases.
pub const ENVELOPE: &str = "cmux.api/1";

/// Link services represented in the committed phone registry profile.
pub const LINK_SERVICES: &[LinkService] = &[
    LinkService { name: "api", capability: Some(CAPABILITY), meaning: "The phone method registry." },
    LinkService {
        name: "auth",
        capability: None,
        meaning: "Pairing and the link's proof of who the phone is.",
    },
    LinkService { name: "echo", capability: None, meaning: "Bytes back, for path checks." },
    LinkService { name: "daemon", capability: None, meaning: "Lines to the cmux-tui daemon." },
    LinkService { name: "chief", capability: None, meaning: "Lines to the Chief's conversation owner." },
    LinkService { name: "acpmux", capability: None, meaning: "JSON-RPC to this Mac's acpmux." },
    LinkService {
        name: "cloud-directory",
        capability: Some("cloud-directory-v1"),
        meaning: "The owner's Cloud machines.",
    },
    LinkService {
        name: "cloud-acpmux",
        capability: Some("cloud-acpmux-v1"),
        meaning: "acpmux on an owner's Cloud machine.",
    },
    LinkService { name: "file", capability: None, meaning: "One file's bytes." },
    LinkService {
        name: "file-preview",
        capability: Some("file-preview-v1"),
        meaning: "A file's size frame, then its bytes.",
    },
    LinkService { name: "upload", capability: None, meaning: "A file from the phone to the Mac." },
    LinkService {
        name: "version",
        capability: None,
        meaning: "The host and link versions and capabilities.",
    },
    LinkService { name: "machine", capability: None, meaning: "A machine's grants." },
    LinkService {
        name: "needs-you",
        capability: Some("needs-you-v1"),
        meaning: "Chats waiting on the person.",
    },
    LinkService { name: "appearance", capability: Some("appearance-v1"), meaning: "The Mac's theme." },
    LinkService {
        name: "appearance-wallpaper",
        capability: Some("appearance-v1"),
        meaning: "The Mac's wallpaper image.",
    },
    LinkService {
        name: "browser",
        capability: Some("browser-stream-v1"),
        meaning: "A streamed browser tab.",
    },
    LinkService {
        name: "surface",
        capability: Some("surface-stream-v1"),
        meaning: "A streamed simulator or desktop.",
    },
    LinkService {
        name: "localhost",
        capability: Some("localhost-forward-v1"),
        meaning: "A port on the Mac's loopback.",
    },
    LinkService {
        name: "site-data",
        capability: Some("site-data-handoff-v1"),
        meaning: "A tab's cookies and storage for its own site.",
    },
];

/// Whether a registry method is served by this host's live capabilities.
pub fn served(method: &Value, capabilities: &[&str]) -> bool {
    match method.get("capability").and_then(Value::as_str) {
        Some(capability) => capabilities.contains(&capability),
        None => true,
    }
}

fn envelope(mut value: Value) -> Value {
    if let Some(object) = value.as_object_mut() {
        object.insert("envelope".into(), json!(ENVELOPE));
    }
    value
}

fn modern_list(capabilities: &[&str]) -> Value {
    let contract = cmux_mobile_api::contract();
    let mut reply = contract.list(|method| served(method, capabilities));
    let rows = reply.get("methods").and_then(Value::as_array).cloned().unwrap_or_default();
    let mut methods = Vec::new();
    let mut events = Vec::new();
    for row in rows {
        if matches!(row.get("kind").and_then(Value::as_str), Some("notification" | "client_notification")) {
            events.push(row);
        } else {
            methods.push(row);
        }
    }
    if let Some(object) = reply.as_object_mut() {
        object.insert("methods".into(), Value::Array(methods));
        object.insert("events".into(), Value::Array(events));
        object.insert(
            "capabilities".into(),
            Value::Array(capabilities.iter().map(|capability| json!(capability)).collect()),
        );
    }
    envelope(reply)
}

/// Answer one hostd API request. Legacy operation names retain their old
/// direct response shape. The `api.*` aliases add the common envelope marker.
pub fn answer(args: &Value, capabilities: &[&str]) -> Result<Value, (&'static str, String)> {
    let operation = args.get("op").and_then(Value::as_str).unwrap_or("list");
    let (operation, modern) = match operation {
        "api.list" => ("list", true),
        "api.describe" => ("describe", true),
        "api.llms" => ("llms", true),
        "list" | "describe" | "llms" => (operation, false),
        operation => return Err(("bad_request", format!("no api op {operation}"))),
    };
    let contract = cmux_mobile_api::contract();
    let reply = match operation {
        "list" if modern => modern_list(capabilities),
        "list" => contract.list(|method| served(method, capabilities)),
        "describe" => {
            let Some(name) = args.get("method").and_then(Value::as_str) else {
                return Err(("bad_request", "describe needs a method".into()));
            };
            if let Some(method) = contract.method(name)
                && !served(method, capabilities)
            {
                return Err(("not_found", format!("no method {name}")));
            }
            contract.describe(name).ok_or(("not_found", format!("no method {name}")))?
        }
        "llms" => json!({
            "format": "text/markdown",
            "text": contract.llms_txt(|method| served(method, capabilities)),
        }),
        _ => unreachable!(),
    };
    Ok(if modern && operation != "list" { envelope(reply) } else { reply })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn modern_list_has_envelope_and_legacy_list_stays_direct() {
        let modern = answer(&json!({"op": "api.list"}), &[CAPABILITY]).unwrap();
        assert_eq!(modern["envelope"], ENVELOPE);
        assert!(modern["methods"].is_array());
        assert!(modern["events"].is_array());
        assert_eq!(modern["capabilities"], json!([CAPABILITY]));
        let legacy = answer(&json!({"op": "list"}), &[CAPABILITY]).unwrap();
        assert!(legacy.get("envelope").is_none());
        assert_eq!(legacy["digest"], modern["digest"]);
    }

    #[test]
    fn modern_describe_and_llms_use_envelope() {
        let described = answer(&json!({"op": "api.describe", "method": "link/version"}), &[]).unwrap();
        assert_eq!(described["envelope"], ENVELOPE);
        assert!(described["methods"].is_array());
        let llms = answer(&json!({"op": "api.llms"}), &[]).unwrap();
        assert_eq!(llms["envelope"], ENVELOPE);
        assert!(llms["text"].as_str().unwrap().contains("link/version"));
    }

    #[test]
    fn capability_filter_and_errors_are_stable() {
        let without_api = answer(&json!({"op": "api.list"}), &[]).unwrap();
        let names: Vec<&str> = without_api["methods"]
            .as_array()
            .unwrap()
            .iter()
            .filter_map(|method| method["name"].as_str())
            .collect();
        assert!(!names.contains(&"link/api"));
        assert!(names.contains(&"link/version"));
        assert_eq!(answer(&json!({"op": "api.describe"}), &[]).unwrap_err().0, "bad_request");
        assert_eq!(
            answer(&json!({"op": "api.describe", "method": "link/api"}), &[]).unwrap_err().0,
            "not_found"
        );
        assert_eq!(answer(&json!({"op": "api.nope"}), &[]).unwrap_err().0, "bad_request");
    }
}
