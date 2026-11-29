use std::collections::{HashMap, VecDeque};

use serde_json::json;

use super::*;

/// A fake acpmux. It refuses the first `refusals` initializes, and refuses
/// any other request made before an initialize succeeded, as an
/// uninitialized connection would. It answers in order, or in reverse order
/// within each flight when `reverse` is set. It records every flight (the
/// requests posted between two reads).
#[derive(Default)]
struct Fake {
    refusals: usize,
    reverse: bool,
    initialized: bool,
    sent: Vec<(String, String)>,
    flights: Vec<Vec<String>>,
    in_flight: Vec<String>,
    pending: Vec<(String, Value)>,
    replies: VecDeque<(String, Value)>,
    stash: HashMap<String, Value>,
}

impl ChatRpc for Fake {
    async fn post(&mut self, id: &str, method: &str, _params: Value) -> Result<(), String> {
        self.sent.push((id.to_owned(), method.to_owned()));
        self.in_flight.push(method.to_owned());
        let reply = match method {
            "initialize" if self.refusals > 0 => {
                self.refusals -= 1;
                json!({"id": id, "error": {"code": -32000, "message": "not ready"}})
            }
            "initialize" => {
                self.initialized = true;
                json!({"id": id, "result": {}})
            }
            _ if !self.initialized => {
                json!({"id": id, "error": {"code": -32002, "message": "not initialized"}})
            }
            _ => json!({"id": id, "result": {"method": method}}),
        };
        self.pending.push((id.to_owned(), reply));
        Ok(())
    }

    async fn answer(&mut self, id: &str) -> Result<Value, String> {
        if !self.in_flight.is_empty() {
            self.flights.push(std::mem::take(&mut self.in_flight));
            let mut flight = std::mem::take(&mut self.pending);
            if self.reverse {
                flight.reverse();
            }
            self.replies.extend(flight);
        }
        if let Some(reply) = self.stash.remove(id) {
            return Ok(reply);
        }
        while let Some((got, reply)) = self.replies.pop_front() {
            if got == id {
                return Ok(reply);
            }
            self.stash.insert(got, reply);
        }
        Err(format!("no reply to {id}"))
    }
}

fn requests() -> ChatOpenRequests {
    ChatOpenRequests {
        initialize: json!({"protocolVersion": 1}),
        watch: json!({"enabled": true}),
        attach: json!({"sessionId": "s"}),
    }
}

/// On a paused clock: the backoff passes at once, and the time it took is
/// returned.
fn block<F: Future>(future: F) -> (F::Output, Duration) {
    tokio::runtime::Builder::new_current_thread()
        .enable_time()
        .start_paused(true)
        .build()
        .expect("runtime")
        .block_on(async {
            let began = tokio::time::Instant::now();
            let out = future.await;
            (out, began.elapsed())
        })
}

fn methods(names: &[&str]) -> Vec<String> {
    names.iter().map(|name| (*name).to_owned()).collect()
}

fn attaches(fake: &Fake) -> usize {
    fake.sent.iter().filter(|(_, method)| method == "_acpmux/attach").count()
}

#[test]
fn serial_waits_for_initialize_and_watch_before_attach() {
    let mut fake = Fake::default();
    let (opened, _) = block(open_chat(&mut fake, &requests(), false));
    assert_eq!(opened.expect("open").attach_id, "attach");
    assert_eq!(fake.flights, vec![methods(&["initialize", "_acpmux/watch"]), methods(&["_acpmux/attach"])]);
}

#[test]
fn pipelined_sends_all_three_in_one_flight() {
    let mut fake = Fake::default();
    let (opened, _) = block(open_chat(&mut fake, &requests(), true));
    let opened = opened.expect("open");
    assert!(!opened.retried);
    assert_eq!(opened.attach["result"]["method"], "_acpmux/attach");
    assert_eq!(fake.flights, vec![methods(&["initialize", "_acpmux/watch", "_acpmux/attach"])]);
}

#[test]
fn replies_out_of_order_still_match_their_requests() {
    for pipelined in [false, true] {
        let mut fake = Fake { reverse: true, ..Fake::default() };
        let (opened, _) = block(open_chat(&mut fake, &requests(), pipelined));
        let opened = opened.expect("open");
        assert_eq!(opened.watch["result"]["method"], "_acpmux/watch", "pipelined={pipelined}");
        assert_eq!(opened.attach["result"]["method"], "_acpmux/attach", "pipelined={pipelined}");
        assert_eq!(opened.initialize["id"], "init");
    }
}

#[test]
fn refused_initialize_drops_the_attach_and_resends_it_once_after_backoff() {
    let mut fake = Fake { refusals: 1, ..Fake::default() };
    let (opened, took) = block(open_chat(&mut fake, &requests(), true));
    let opened = opened.expect("open");
    assert!(opened.retried);
    assert_eq!(opened.attach_id, "attach.retry");
    assert_eq!(opened.attach["result"]["method"], "_acpmux/attach");
    assert_eq!(attaches(&fake), 2, "the first attach and one resend");
    assert!(took >= RETRY_BACKOFF, "retried after {took:?}");
    // The first try's attach was refused (sent before initialize succeeded)
    // and dropped; the retry's went in its own flight.
    assert_eq!(
        fake.flights,
        vec![
            methods(&["initialize", "_acpmux/watch", "_acpmux/attach"]),
            methods(&["initialize", "_acpmux/watch", "_acpmux/attach"]),
        ]
    );
}

#[test]
fn serial_retries_a_refused_initialize_the_same_way() {
    let mut fake = Fake { refusals: 1, ..Fake::default() };
    let (opened, took) = block(open_chat(&mut fake, &requests(), false));
    let opened = opened.expect("open");
    assert!(opened.retried);
    assert_eq!(opened.attach_id, "attach.retry");
    assert_eq!(attaches(&fake), 1, "serial sends no attach before initialize succeeds");
    assert!(took >= RETRY_BACKOFF);
}

#[test]
fn initialize_refused_twice_fails_the_open_with_one_retry() {
    for pipelined in [false, true] {
        let mut fake = Fake { refusals: 5, ..Fake::default() };
        let (error, _) = block(open_chat(&mut fake, &requests(), pipelined));
        let error = error.expect_err("refused");
        assert!(error.starts_with("init.retry:"), "{error}");
        let inits = fake.sent.iter().filter(|(_, method)| method == "initialize").count();
        assert_eq!(inits, 2, "one retry, no loop (pipelined={pipelined})");
    }
}

#[test]
fn flag_parses_on_values_and_defaults_off() {
    for on in ["1", "on", "true", "TRUE", " On "] {
        assert!(pipelined_flag(Some(on)), "{on:?}");
    }
    for off in [None, Some("0"), Some("off"), Some("false"), Some(""), Some("yes"), Some("2")] {
        assert!(!pipelined_flag(off), "{off:?}");
    }
}
