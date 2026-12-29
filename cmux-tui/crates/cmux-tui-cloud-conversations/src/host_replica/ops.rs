//! Forwarded ops and the off switch of the host replica publisher
//! (split from host_replica.rs for the god-file budget).

use std::collections::{HashMap, VecDeque};
use std::sync::atomic::Ordering;
use std::time::Instant;

use serde_json::{Map, Value, json};

use super::super::service::{CloudWire, WireRecv};
use super::{DECIDED_KEYS, Driver, Ended, MAX_KEY_CHARS, Phase, Use};
use cmux_json::JsonSet as _;

/// One decided forwarded op: its answer frames without `to`.
#[derive(Clone)]
pub(super) struct Answer {
    pub(super) ok: bool,
    pub(super) sequence: u64,
    frames: Vec<Value>,
}

#[derive(Default)]
pub(super) struct Decided {
    order: VecDeque<String>,
    answers: HashMap<String, Answer>,
}

impl Decided {
    pub(super) fn get(&self, key: &str) -> Option<&Answer> {
        self.answers.get(key)
    }

    fn put(&mut self, key: String, answer: Answer) {
        if self.answers.insert(key.clone(), answer).is_none() {
            self.order.push_back(key);
        }
        while self.order.len() > DECIDED_KEYS {
            if let Some(old) = self.order.pop_front() {
                self.answers.remove(&old);
            }
        }
    }
}

impl Driver {
    pub(super) fn on_frame(
        &mut self,
        lease: &Use,
        stream: &str,
        is_chief: bool,
        wire: &mut dyn CloudWire,
        frame: &Value,
    ) -> Result<(), String> {
        match frame.get("t").and_then(Value::as_str) {
            Some("snapshot.request") if is_chief => {
                self.chief_snapshot_request(stream, wire, frame)
            }
            Some("snapshot.request") => {
                if let Some(to) = frame.get("to").and_then(Value::as_str) {
                    let decided: Vec<Value> = frame
                        .get("pending")
                        .and_then(Value::as_array)
                        .into_iter()
                        .flatten()
                        .filter_map(Value::as_str)
                        .take(1000)
                        .filter_map(|key| {
                            self.decided.get(key).map(|a| {
                                json!({ "idempotency_key": key, "ok": a.ok, "sequence": a.sequence })
                            })
                        })
                        .collect();
                    let seq = self.inner.lock().published_seq;
                    let Some(state) = self
                        .last_state
                        .as_deref()
                        .and_then(|t| serde_json::from_str::<Value>(t).ok())
                    else {
                        return Ok(());
                    };
                    let state = match self.at_rest(stream, seq, state) {
                        Ok(state) => state,
                        Err(why) => {
                            self.inner.set_phase(Phase::Online, Some(why));
                            return Ok(());
                        }
                    };
                    let answer = json!({ "t": "snapshot", "to": to, "stream": stream, "seq": seq,
                        "state": state, "decided": decided });
                    return wire.send(&answer.to_string()).map_err(|error| error.0);
                }
                self.publish(lease, stream, wire, true)
            }
            Some("op") => self.on_op(lease, stream, wire, frame),
            Some("error") => {
                let code = frame.get("code").and_then(Value::as_str).unwrap_or("error");
                self.inner.set_phase(Phase::Online, Some(format!("replica refused: {code}")));
                Ok(())
            }
            _ => Ok(()),
        }
    }

    pub(super) fn on_op(
        &mut self,
        lease: &Use,
        stream: &str,
        wire: &mut dyn CloudWire,
        frame: &Value,
    ) -> Result<(), String> {
        let Some(to) = frame["to"].as_str() else { return Ok(()) };
        let key = frame["idempotency_key"].as_str().unwrap_or("");
        let send = |wire: &mut dyn CloudWire, frames: &[Value]| -> Result<(), String> {
            for f in frames {
                let mut f = f.clone();
                f.set("to", json!(to));
                wire.send(&f.to_string()).map_err(|error| error.0)?;
            }
            Ok(())
        };
        if key.is_empty() || key.len() > MAX_KEY_CHARS {
            // Answered (so the reader does not wait) and never recorded.
            let tx = self.inner.tx();
            return send(
                wire,
                &[
                    json!({ "t": "reject", "tx": tx, "stream": stream, "idempotency_key": key, "code": "validation.invalid",
                            "message": format!("idempotency_key must be 1-{MAX_KEY_CHARS} characters"), "retryable": false, "replayed": false }),
                    json!({ "t": "request-settled", "tx": tx, "idempotency_key": key, "stream": stream, "sequence": 0, "ok": false }),
                ],
            );
        }
        if let Some(answer) = self.decided.get(key) {
            let mut frames = answer.frames.clone();
            for f in &mut frames {
                if f["t"] == "result" || f["t"] == "reject" {
                    f["replayed"] = json!(true);
                }
            }
            return send(wire, &frames);
        }
        let tx = self.inner.tx();
        let refuse = |code: &str, message: String, retryable: bool| Answer {
            ok: false,
            sequence: 0,
            frames: vec![
                json!({ "t": "reject", "tx": tx, "stream": stream, "idempotency_key": key, "code": code,
                        "message": message, "retryable": retryable, "replayed": false }),
                json!({ "t": "request-settled", "tx": tx, "idempotency_key": key, "stream": stream, "sequence": 0, "ok": false }),
            ],
        };
        let principal = frame.get("principal");
        let principal_user =
            principal.and_then(|p| p.get("user")).and_then(Value::as_str).unwrap_or("");
        let has_agent = principal.and_then(|p| p.get("agent")).is_some_and(|a| !a.is_null());
        let answer = if frame.get("stream").and_then(Value::as_str) != Some(stream) {
            refuse("validation.invalid", "not a stream of this host".into(), false)
        } else if principal_user != lease.user || has_agent {
            // HostDO admits only the owner; the host checks again.
            refuse("auth.forbidden", "only the host's owner may change it".into(), false)
        } else {
            let op = frame.get("op").and_then(Value::as_str).unwrap_or("");
            let empty_params = Value::Object(Map::new());
            let params = frame.get("params").unwrap_or(&empty_params);
            match self.source.apply(op, params, key, principal_user) {
                Ok(value) => {
                    // The change is published before the answer, so the settle names its seq.
                    self.inner.changed.store(false, Ordering::Release);
                    let sequence = self.publish_after_op(lease, stream, wire)?;
                    Answer {
                        ok: true,
                        sequence,
                        frames: vec![
                            json!({ "t": "result", "tx": tx, "idempotency_key": key, "value": value,
                                    "revision": sequence.to_string(), "replayed": false }),
                            json!({ "t": "request-settled", "tx": tx, "idempotency_key": key, "stream": stream, "sequence": sequence, "ok": true }),
                        ],
                    }
                }
                Err(refusal) => refuse(&refusal.code, refusal.message, refusal.retryable),
            }
        };
        let retryable_refusal = answer
            .frames
            .first()
            .and_then(|f| f.get("retryable"))
            .and_then(Value::as_bool)
            .unwrap_or(false);
        send(wire, &answer.frames)?;
        // A retryable refusal decides nothing: the same key may run later.
        if !retryable_refusal {
            self.decided.put(key.to_string(), answer);
        }
        Ok(())
    }

    /// The off switch: `replica.purge`, wait for `replica.purged`, drop the lease.
    pub(super) fn purge(&mut self, lease: &Use, wire: &mut dyn CloudWire) -> Ended {
        self.inner.set_phase(Phase::Purging, None);
        if let Err(error) = wire.send(r#"{"t":"replica.purge"}"#) {
            return Ended::Dropped(error.0);
        }
        let now = Instant::now();
        let deadline = now.checked_add(self.inner.options.purge_timeout).unwrap_or(now);
        while Instant::now() < deadline {
            match wire.recv(self.inner.options.poll) {
                WireRecv::Text(text) => {
                    let frame = serde_json::from_str::<Value>(&text).unwrap_or(Value::Null);
                    let kind = frame.get("t").and_then(Value::as_str);
                    if kind == Some("replica.purged") {
                        let mut state = self.inner.lock();
                        if state.lease.as_ref().map(|l| l.generation) == Some(lease.generation) {
                            state.lease = None;
                        }
                        state.purge = false;
                        state.host = None;
                        // The seq stays: it never goes back in this daemon.
                        state.published_seq = 0;
                        state.phase = Phase::Off;
                        self.last_state = None;
                        return Ended::Purged;
                    }
                    if kind == Some("op")
                        && let Some(to) = frame.get("to").and_then(Value::as_str)
                    {
                        // An op that arrives while the replica turns off is not run.
                        let key =
                            frame.get("idempotency_key").and_then(Value::as_str).unwrap_or("");
                        let stream = frame.get("stream").and_then(Value::as_str).unwrap_or("");
                        let tx = self.inner.tx();
                        for f in [
                            json!({ "t": "reject", "to": to, "tx": tx, "stream": stream, "idempotency_key": key, "code": "owner_unreachable",
                                    "message": "the host is turning the replica off", "retryable": true, "replayed": false }),
                            json!({ "t": "request-settled", "to": to, "tx": tx, "idempotency_key": key, "stream": stream, "sequence": 0, "ok": false }),
                        ] {
                            if let Err(error) = wire.send(&f.to_string()) {
                                return Ended::Dropped(error.0);
                            }
                        }
                    }
                }
                WireRecv::Idle => {}
                WireRecv::Closed { code } => return self.closed(lease, code),
            }
        }
        Ended::Dropped("replica.purge was not confirmed".into())
    }
}
