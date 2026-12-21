//! Order the initial OpenCode model answer against the provider's
//! config updates. The ACP reader sees both in order, while callers
//! waiting on a response and the inbound task may wake in either order.

use super::*;
use std::sync::{Arc, Weak};

/// Only OpenCode needs the picker. Discovery outlives an individual
/// write, but the order of a reply matters only to its own request.
#[derive(Default)]
pub(in crate::hub) struct Picker {
    launch_harness: std::sync::OnceLock<String>,
    discovery: std::sync::OnceLock<Weak<StartModel>>,
    write: StdMutex<Weak<Write>>,
    pub(in crate::hub) serial: tokio::sync::Mutex<()>,
}

pub(in crate::hub) struct StartModel {
    tap: u64,
    sid: String,
    model: String,
    advertised: std::sync::atomic::AtomicBool,
    changed: tokio::sync::Notify,
}

#[derive(Default)]
struct Wire {
    request: Option<Id>,
    acknowledged: bool,
    newer: Option<Value>,
}

pub(in crate::hub) struct Write {
    tap: u64,
    sid: String,
    id: String,
    value: Value,
    wire: StdMutex<Wire>,
}

pub(in crate::hub) fn advertises(options: Option<&Value>, id: &str) -> bool {
    crate::hub::model_options::model_config_option(options).is_some_and(|option| {
        crate::model_catalog::choices(option).iter().any(|(key, _)| key == id)
    })
}

/// Provider profiles can have their own family while running OpenCode ACP.
pub(in crate::hub) fn uses_picker(name: &str, profile: &crate::config::HarnessProfile) -> bool {
    crate::config::derive_family(name, profile) == "opencode"
        || crate::config::base_agent(name, profile) == "opencode"
}

impl Hub {
    /// Fallback can replace a harness in the same chat. A restored or
    /// forked chat can also miss the initial startup path altogether.
    /// Only the storage belongs to the session. The active profile
    /// decides whether this write needs the OpenCode protocol.
    pub(in crate::hub) async fn opencode_picker<'a>(
        &self,
        session: &'a Session,
    ) -> Option<&'a Picker> {
        let cfg = self.config.read().await;
        let active = session.read_meta(|m| {
            // Folder profiles are resolved at launch and never join
            // the global catalog. Retain that resolution when absent.
            // Prefer the current harness on fallback: the chat may
            // still carry its original family.
            match cfg.harnesses.get(&m.harness) {
                Some(profile) => uses_picker(&m.harness, profile),
                None => {
                    m.family.as_deref() == Some("opencode")
                        || session.picker().and_then(|p| p.launch_harness.get()) == Some(&m.harness)
                }
            }
        });
        active.then(|| session.enable_picker())
    }
}

impl Session {
    pub(in crate::hub) fn remember_launch_picker(&self, name: &str) {
        self.enable_picker().launch_harness.get_or_init(|| name.to_owned());
    }

    /// Match the same thought_level alias the portable effort setter
    /// resolved, including a provider-specific ID such as depth.
    pub(in crate::hub) fn picker_effort(&self, id: &str) -> bool {
        id != "model"
            && self.read_meta(|m| {
                m.config_options
                    .as_deref()
                    .and_then(Value::as_array)
                    .and_then(|options| crate::model_catalog::effort_option_id(options))
                    .as_deref()
                    == Some(id)
            })
    }

    pub(in crate::hub) fn enable_picker(&self) -> &Picker {
        self.inbound_channel().picker.get_or_init(Default::default)
    }

    pub(in crate::hub) fn picker(&self) -> Option<&Picker> {
        self.inbound.get()?.picker.get().map(Box::as_ref)
    }

    pub(in crate::hub) fn watch_start_model(&self, model: &str) -> Option<Arc<StartModel>> {
        // Legacy session/new may contain only models. A later update
        // can introduce configOptions for the first time.
        let watcher = Arc::new(StartModel {
            tap: self.taps.load(Ordering::SeqCst),
            sid: self.read_meta(|m| m.agent_session_id.clone())?,
            model: model.to_owned(),
            advertised: Default::default(),
            changed: Default::default(),
        });
        self.picker()?.discovery.set(Arc::downgrade(&watcher)).ok()?;
        Some(watcher)
    }
}

impl Picker {
    /// Wake discovery only once the ordered inbox has installed
    /// the catalog. A tap runs before an update even enters the queue.
    pub(in crate::hub) fn applied(&self, session: &Session, sid: Option<&str>) {
        if let Some(w) = self.discovery.get().and_then(Weak::upgrade)
            && sid == Some(w.sid.as_str())
        {
            let offered = w.current(session);
            w.advertised.store(offered, Ordering::Release);
            if offered {
                w.changed.notify_one();
            }
        }
    }

    pub(in crate::hub) fn begin(&self, session: &Session, option: &Value) -> Option<Arc<Write>> {
        let id = option.get("id")?.as_str()?;
        if id != "model"
            && !crate::hub::start_defaults::is_effort_id(id)
            && !session.picker_effort(id)
        {
            return None;
        }
        let write = Arc::new(Write {
            tap: session.taps.load(Ordering::SeqCst),
            sid: session.read_meta(|m| m.agent_session_id.clone())?,
            id: id.to_owned(),
            value: option.get("currentValue")?.clone(),
            wire: Default::default(),
        });
        *self.write.lock().unwrap_or_else(|e| e.into_inner()) = Arc::downgrade(&write);
        Some(write)
    }

    pub(in crate::hub) fn observe(&self, tap: u64, dir: Direction, msg: &Message) {
        let write =
            self.write.lock().unwrap_or_else(|e| e.into_inner()).upgrade().filter(|w| w.tap == tap);
        match (dir, msg) {
            (Direction::Out, Message::Request { id, method, params: Some(p) })
                if method == method::SESSION_SET_CONFIG_OPTION =>
            {
                if let Some(w) = write
                    && p.get("sessionId").and_then(Value::as_str) == Some(w.sid.as_str())
                    && p.get("configId").and_then(Value::as_str) == Some(w.id.as_str())
                    && p.get("value") == Some(&w.value)
                {
                    w.wire.lock().unwrap_or_else(|e| e.into_inner()).request = Some(id.clone());
                }
            }
            (Direction::In, Message::Response { id, .. }) => {
                if let Some(w) = write {
                    let mut state = w.wire.lock().unwrap_or_else(|e| e.into_inner());
                    if state.request.as_ref() == Some(id) {
                        state.request = None;
                        state.acknowledged = true;
                    }
                }
            }
            (Direction::In, Message::Notification { method, params: Some(p) })
                if method == method::SESSION_UPDATE
                    && p.pointer("/update/sessionUpdate").and_then(Value::as_str)
                        == Some("config_option_update") =>
            {
                let Some(opts) = p.pointer("/update/configOptions").filter(|o| o.is_array()) else {
                    return;
                };
                if let Some(w) = write
                    && p.get("sessionId").and_then(Value::as_str) == Some(w.sid.as_str())
                {
                    let mut state = w.wire.lock().unwrap_or_else(|e| e.into_inner());
                    if state.acknowledged {
                        state.newer = Some(opts.clone());
                    }
                }
            }
            _ => {}
        }
    }
}

impl StartModel {
    pub(in crate::hub) async fn offered(&self, selection: std::time::Duration) -> bool {
        // A cold picker can take longer than the normal discovery
        // interval just to answer. Allow one more measured round trip
        // for its provider update, bounded even on a stalled machine.
        // timeout: no matching update preserves the original error.
        use std::time::Duration;
        let grace = Duration::from_secs(3) + selection.min(Duration::from_secs(9));
        tokio::time::timeout(grace, async {
            while !self.advertised.load(Ordering::Acquire) {
                self.changed.notified().await;
            }
        })
        .await
        .is_ok()
    }

    pub(in crate::hub) fn current(&self, s: &Session) -> bool {
        self.tap == s.taps.load(Ordering::SeqCst)
            && s.read_meta(|m| {
                m.agent_session_id.as_deref() == Some(self.sid.as_str())
                    && advertises(m.config_options.as_deref(), &self.model)
            })
    }
}

impl Write {
    /// Apply the latest options before releasing the tap, even when
    /// rejecting a change. A rejected choice never enters the journal.
    pub(in crate::hub) fn publish(
        &self,
        reply: &mut Value,
        apply: impl FnOnce(Value),
    ) -> Result<(), RpcError> {
        let state = self.wire.lock().unwrap_or_else(|e| e.into_inner());
        let options = reply.get("configOptions").filter(|v| v.is_array());
        let selected = |opts: &Value| {
            opts.as_array().is_some_and(|list| {
                list.iter().any(|o| {
                    o.get("id").and_then(Value::as_str) == Some(self.id.as_str())
                        && o.get("currentValue") == Some(&self.value)
                })
            })
        };
        if let Some(latest) = state.newer.as_ref().or(options) {
            apply(latest.clone());
        }
        if state.acknowledged
            && options.is_some_and(selected)
            && state.newer.as_ref().is_none_or(selected)
        {
            // A client can have observed this same update before
            // receiving the RPC result. Don't rewind its catalog.
            if let (Some(latest), Some(options)) = (&state.newer, reply.get_mut("configOptions")) {
                *options = latest.clone();
            }
            Ok(())
        } else {
            Err(RpcError::invalid_params(format!(
                "OpenCode did not select {} {}",
                self.id, self.value
            )))
        }
    }
}

#[cfg(all(test, acpmux_tests_hub))]
mod tests {
    use super::*;

    // Model the ACP reader running ahead of the RPC task. Two lines
    // printed together by an agent cannot force this task ordering.
    #[test]
    fn opencode_later_config_wins_before_publishing_to_the_client() {
        for id in ["model", "effort"] {
            for newer in [None, Some("chosen"), Some("reset")] {
                let picker = Picker::default();
                let option = json!({"id":id,"currentValue":"chosen"});
                let write = Arc::new(Write {
                    tap: 4,
                    sid: "late".into(),
                    id: id.to_owned(),
                    value: json!("chosen"),
                    wire: Default::default(),
                });
                *picker.write.lock().unwrap() = Arc::downgrade(&write);
                let mut reply = json!({"configOptions":[option]});
                let initial = reply["configOptions"].clone();
                let notify = |tap, sid: &str, choice: &str| {
                    let options = json!([{"id":id,"currentValue":choice,"options":[{"value":"extra/provider"}]}]);
                    picker.observe(tap,Direction::In,&Message::notification(method::SESSION_UPDATE,
                        json!({"sessionId":sid,"update":{"sessionUpdate":"config_option_update","configOptions":options}})));
                    options
                };
                picker.observe(
                    4,
                    Direction::Out,
                    &Message::request(
                        17,
                        method::SESSION_SET_CONFIG_OPTION,
                        json!({"sessionId":"late","configId":id,"value":"chosen"}),
                    ),
                );
                picker.observe(4, Direction::In, &Message::ok(json!(18), reply.clone()));
                notify(4, "late", "old");
                picker.observe(4, Direction::In, &Message::ok(json!(17), reply.clone()));
                let expected = newer.map(|choice| notify(4, "late", choice)).unwrap_or(initial);
                notify(4, "another", "foreign");
                notify(3, "late", "previous");
                let mut installed = None;
                let result = write.publish(&mut reply, |options| installed = Some(options));
                assert_eq!(installed.as_ref(), Some(&expected), "daemon {id} {newer:?}");
                assert_eq!(result.is_ok(), newer != Some("reset"), "selection {id} {newer:?}");
                if result.is_ok() {
                    assert_eq!(reply["configOptions"], expected, "client {id} {newer:?}");
                }
            }
        }
    }
}
