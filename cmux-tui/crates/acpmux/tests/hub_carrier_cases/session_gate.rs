//! Machine B's session gate in the hub carrier tests.

use serde_json::{Value, json};

/// What machine B lets a session circuit reach: its consent, decided as a daemon decides it
/// (`session_service::decide`), and its own cmux-tui session socket. Counts the asks it records.
pub struct TestSessionGate {
    pub consent: std::sync::Mutex<Value>,
    pub socket: std::path::PathBuf,
    pub asks: std::sync::Mutex<Vec<String>>,
}

#[async_trait::async_trait]
impl acpmux::hub_carrier::SessionGate for TestSessionGate {
    async fn admit(
        &self,
        from: &str,
    ) -> Result<std::path::PathBuf, acpmux::hub_carrier::ServiceRefusal> {
        use acpmux::session_service::{Decision, decide, session_socket};
        let consent = self.consent.lock().unwrap().clone();
        match decide(&consent, Some("user-1"), false) {
            Decision::Admit => session_socket(Some(&self.socket)),
            Decision::Refuse { refusal, ask } => {
                if ask {
                    self.asks.lock().unwrap().push(from.to_owned());
                }
                Err(refusal)
            }
        }
    }

    async fn still_admits(&self) -> bool {
        use acpmux::session_service::{Decision, decide};
        let consent = self.consent.lock().unwrap().clone();
        decide(&consent, Some("user-1"), false) == Decision::Admit
    }
}

pub fn session_consent(signed_in: &str, answered: bool) -> Value {
    let mut consent = json!({"screen": "none", "control": "none", "signedInMachines": signed_in});
    if answered {
        consent["signedInMachinesAnsweredAt"] = json!("1");
        consent["signedInMachinesUser"] = json!("user-1");
    }
    json!({"consentRequired": true, "consent": consent})
}
