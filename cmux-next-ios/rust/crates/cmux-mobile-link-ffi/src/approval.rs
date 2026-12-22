//! Signing keys stay in the Secure Enclave or Android Keystore. The two
//! clients use the same payload encoding as the host that checks their proof.
use cmux_mobile_link::approval::{answer_digest, joined};
use serde_json::Value;

/// Digest of the answer as sent. A JSON null (no answer) signs an empty field.
/// Invalid input returns None, distinct from an absent answer.
#[uniffi::export]
pub fn approval_digest(json: String) -> Option<String> {
    let value = serde_json::from_str::<Value>(&json).ok()?;
    Some(if value.is_null() { String::new() } else { answer_digest(&value) })
}

/// Domain and ordered fields separated by single NUL bytes.
#[uniffi::export]
pub fn approval_bytes(domain: String, parts: Vec<String>) -> Vec<u8> {
    joined(&domain, &parts.iter().map(String::as_str).collect::<Vec<_>>())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn both_clients_hash_the_wire_form() {
        let answer = r#"{"selections":{"q1":["b","a"]},"note":"ok"}"#;
        assert_eq!(
            approval_digest(answer.into()).as_deref(),
            Some("cb8e07eaf77edb7c15c3ceb327ec738655893099180928f4d3ce7d8958716d3e"),
        );
        assert_eq!(approval_digest("null".into()), Some(String::new()));
        assert_eq!(approval_digest("invalid".into()), None);
        assert_eq!(approval_bytes("test".into(), vec!["mark".into(), String::new()]), b"test\0mark\0");
    }
}
