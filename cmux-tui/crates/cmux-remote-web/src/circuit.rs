//! A circuit to one of the person's own machines (its acpmux's hub carrier).
//!
//! The Noise handshake is the session's. After the welcome there are no link-ready, frames, lanes
//! or resume: the browser's first record names one service, the machine answers it in one record,
//! and from then on each record is raw bytes of that service. A circuit that ends is over; the
//! page dials a new one with a new client.

use std::collections::VecDeque;

use serde::Deserialize;
use wasm_bindgen::prelude::*;

use super::{
    HandshakeState, RemoteWebClient, RemoteWebConfig, RemoteWebError, encrypt_record, js_error,
};

const HELLO_MAGIC: &[u8] = b"\0cmux-circuit/1\n";
/// What the machine takes as a service hello, its magic included.
const MAX_HELLO_BYTES: usize = 1024;
const RECORD_BYTES: usize = 16 * 1024;
/// What may wait for the socket before `send_bytes` refuses.
const MAX_WAITING_RECORDS: usize = 256;

#[derive(Debug, Default)]
enum ServicePhase {
    #[default]
    Idle,
    Asked,
    Open,
    Refused(String),
}

#[derive(Debug, Default)]
pub(crate) struct Circuit {
    service: ServicePhase,
    received: VecDeque<Vec<u8>>,
}

#[derive(Debug, Deserialize)]
struct ServiceAnswer {
    ok: bool,
    reason: Option<String>,
    error: Option<String>,
}

impl RemoteWebClient {
    /// A client for one circuit to an own machine.
    pub fn circuit_from_config(config: RemoteWebConfig) -> Result<Self, RemoteWebError> {
        let mut client = Self::from_config(config)?;
        client.circuit = Some(Circuit::default());
        Ok(client)
    }

    /// Ask the machine for one service, by its hello's JSON. Once per circuit.
    pub fn open_service(&mut self, hello: &str) -> Result<(), RemoteWebError> {
        let idle = self.circuit.as_ref().is_some_and(|c| matches!(c.service, ServicePhase::Idle));
        if !idle || !matches!(self.state, HandshakeState::Circuit(_)) {
            return Err(self.refuse_operation("open a service"));
        }
        if hello.len().saturating_add(HELLO_MAGIC.len()) > MAX_HELLO_BYTES || hello.contains('\n') {
            return Err(RemoteWebError::InvalidMessage("the service hello is malformed".into()));
        }
        serde_json::from_str::<serde_json::Map<String, serde_json::Value>>(hello)?;
        self.seal(&[HELLO_MAGIC, hello.as_bytes()].concat())?;
        if let Some(circuit) = &mut self.circuit {
            circuit.service = ServicePhase::Asked;
        }
        Ok(())
    }

    /// The machine opened the service: bytes go both ways.
    pub fn service_open(&self) -> bool {
        self.circuit.as_ref().is_some_and(|c| matches!(c.service, ServicePhase::Open))
    }

    /// Why the machine refused the service, once it did (`reason: text`).
    pub fn service_refused(&self) -> Option<&str> {
        match &self.circuit.as_ref()?.service {
            ServicePhase::Refused(why) => Some(why),
            ServicePhase::Idle | ServicePhase::Asked | ServicePhase::Open => None,
        }
    }

    /// Send bytes to the open service, all or none of them.
    pub fn send_bytes(&mut self, bytes: &[u8]) -> Result<(), RemoteWebError> {
        if !self.service_open() || !matches!(self.state, HandshakeState::Circuit(_)) {
            return Err(self.refuse_operation("send bytes"));
        }
        let records = bytes.len().div_ceil(RECORD_BYTES);
        if self.outbound.len().saturating_add(records) > MAX_WAITING_RECORDS {
            return Err(RemoteWebError::Backpressure);
        }
        for record in bytes.chunks(RECORD_BYTES) {
            self.seal(record)?;
        }
        Ok(())
    }

    /// The service's next bytes, as they came: a record is not a line.
    pub fn next_bytes(&mut self) -> Option<Vec<u8>> {
        self.circuit.as_mut()?.received.pop_front()
    }

    /// A record after the welcome; `false` when the machine refused and the circuit is over.
    pub(crate) fn take_circuit_record(&mut self, record: Vec<u8>) -> Result<bool, RemoteWebError> {
        let Some(circuit) = &mut self.circuit else {
            return Err(self.refuse_operation("receive"));
        };
        match circuit.service {
            ServicePhase::Open => {
                if !record.is_empty() {
                    circuit.received.push_back(record);
                }
                Ok(true)
            }
            ServicePhase::Asked => {
                let answer: ServiceAnswer = serde_json::from_slice(&record)?;
                if answer.ok {
                    circuit.service = ServicePhase::Open;
                    return Ok(true);
                }
                circuit.service = ServicePhase::Refused(format!(
                    "{}: {}",
                    answer.reason.unwrap_or_else(|| "refused".into()),
                    answer.error.unwrap_or_else(|| "no reason given".into())
                ));
                Ok(false)
            }
            ServicePhase::Idle | ServicePhase::Refused(_) => Err(RemoteWebError::Protocol(
                "the machine spoke before it was asked for a service".into(),
            )),
        }
    }

    fn seal(&mut self, plaintext: &[u8]) -> Result<(), RemoteWebError> {
        let HandshakeState::Circuit(secure) = &mut self.state else {
            return Err(self.refuse_operation("send"));
        };
        let record = encrypt_record(secure, plaintext)?;
        self.outbound.push_back(record);
        Ok(())
    }

    fn refuse_operation(&self, operation: &'static str) -> RemoteWebError {
        RemoteWebError::InvalidState { state: self.state(), operation }
    }
}

#[wasm_bindgen]
impl RemoteWebClient {
    /// A client for one circuit to an own machine: `daemon_key` is that machine's Noise key from
    /// the signed-in platform answer, and `private_key` is this browser's enrolled device key.
    #[wasm_bindgen(js_name = circuit)]
    pub fn wasm_circuit(
        private_key: &[u8],
        daemon_key: &[u8],
        session_id: &[u8],
        device_name: String,
    ) -> Result<RemoteWebClient, JsValue> {
        let mut client = Self::new(private_key, daemon_key, session_id, device_name, None)?;
        client.circuit = Some(Circuit::default());
        Ok(client)
    }

    #[wasm_bindgen(js_name = openService)]
    pub fn wasm_open_service(&mut self, hello: &str) -> Result<(), JsValue> {
        self.open_service(hello).map_err(js_error)
    }

    #[wasm_bindgen(js_name = serviceOpen)]
    pub fn wasm_service_open(&self) -> bool {
        self.service_open()
    }

    #[wasm_bindgen(js_name = serviceRefused)]
    pub fn wasm_service_refused(&self) -> Option<String> {
        self.service_refused().map(str::to_owned)
    }

    #[wasm_bindgen(js_name = sendBytes)]
    pub fn wasm_send_bytes(&mut self, bytes: &[u8]) -> Result<(), JsValue> {
        self.send_bytes(bytes).map_err(js_error)
    }

    #[wasm_bindgen(js_name = nextBytes)]
    pub fn wasm_next_bytes(&mut self) -> Option<Vec<u8>> {
        self.next_bytes()
    }
}

#[cfg(test)]
#[path = "circuit_tests.rs"]
mod tests;
