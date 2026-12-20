//! Order the initial OpenCode model answer against the provider's
//! config updates. The ACP reader sees both in order, while callers
//! waiting on a response and the inbound task may wake in either order.

use super::*;
use std::sync::{Arc, Weak};

#[derive(Default)]
struct Wire {
    advertised: bool,
    request: Option<Id>,
    acknowledged: bool,
    newer: Option<Value>,
}

pub(in crate::hub) struct StartModel {
    tap: u64,
    sid: String,
    model: String,
    wire: StdMutex<Wire>,
    changed: tokio::sync::Notify,
}

pub(in crate::hub) fn advertises(options: Option<&Value>, id: &str) -> bool {
    crate::hub::model_options::model_config_option(options).is_some_and(|option| {
        crate::model_catalog::choices(option).iter().any(|(key, _)| key == id)
    })
}

fn current(options: Option<&Value>) -> Option<&str> {
    crate::hub::model_options::model_config_option(options)
        .and_then(|option| option.get("currentValue"))
        .and_then(Value::as_str)
}

impl Session {
    /// A single new session owns the live listener. The tap holds
    /// only a weak reference, including when the creation is cancelled.
    pub(in crate::hub) fn watch_start_model(&self, model: &str) -> Option<Arc<StartModel>> {
        let sid = self.read_meta(|m| {
            crate::hub::model_options::model_config_option(m.config_options.as_deref())?;
            m.agent_session_id.clone()
        })?;
        let watcher = Arc::new(StartModel {
            tap: self.taps.load(Ordering::SeqCst),
            sid,
            model: model.to_owned(),
            wire: Default::default(),
            changed: Default::default(),
        });
        self.inbound_channel().start_model.set(Arc::downgrade(&watcher)).ok()?;
        Some(watcher)
    }

    pub(in crate::hub) fn starting_model(&self) -> Option<Arc<StartModel>> {
        self.inbound.get()?.start_model.get().and_then(Weak::upgrade)
    }
}

impl StartModel {
    pub(in crate::hub) fn observe(&self, tap: u64, dir: Direction, msg: &Message) {
        if tap != self.tap {
            return;
        }
        match (dir, msg) {
            (Direction::Out, Message::Request { id, method, params: Some(p) })
                if method == method::SESSION_SET_CONFIG_OPTION
                    && p["sessionId"] == self.sid
                    && p["configId"] == "model"
                    && p["value"] == self.model =>
            {
                let mut w = self.wire.lock().unwrap_or_else(|e| e.into_inner());
                w.request = Some(id.clone());
                w.acknowledged = false;
                w.newer = None;
            }
            (Direction::In, Message::Response { id, .. }) => {
                let mut w = self.wire.lock().unwrap_or_else(|e| e.into_inner());
                if w.request.as_ref() == Some(id) {
                    w.request = None;
                    w.acknowledged = true;
                    w.newer = None;
                }
            }
            (Direction::In, Message::Notification { method, params: Some(p) })
                if method == method::SESSION_UPDATE
                    && p["sessionId"] == self.sid
                    && p.pointer("/update/sessionUpdate").and_then(Value::as_str)
                        == Some("config_option_update") =>
            {
                let Some(opts) = p.pointer("/update/configOptions").filter(|o| o.is_array()) else {
                    return;
                };
                let mut w = self.wire.lock().unwrap_or_else(|e| e.into_inner());
                w.advertised = advertises(Some(opts), &self.model);
                if w.acknowledged {
                    w.newer = Some(opts.clone());
                }
                if w.advertised {
                    self.changed.notify_one();
                }
            }
            _ => {}
        }
    }

    pub(in crate::hub) async fn offered(&self) -> bool {
        // timeout: this is optional provider discovery. Preserve the
        // original refusal if no matching catalog arrives.
        tokio::time::timeout(std::time::Duration::from_secs(3), async {
            while !self.wire.lock().unwrap_or_else(|e| e.into_inner()).advertised {
                self.changed.notified().await;
            }
        })
        .await
        .is_ok()
    }

    pub(in crate::hub) fn asked(&self, option: &Value) -> bool {
        option["id"] == "model" && option["currentValue"] == self.model
    }

    /// The normal inbound queue has already applied older updates.
    /// If a newer one was observed, prefer it even before its async
    /// handler wakes. Otherwise publish this reply before the reader
    /// observes the next model update.
    pub(in crate::hub) fn publish(&self, options: &Value, write: impl FnOnce(Value)) {
        let w = self.wire.lock().unwrap_or_else(|e| e.into_inner());
        write(w.newer.as_ref().unwrap_or(options).clone());
    }

    pub(in crate::hub) fn confirm(&self, response: &Value) -> Result<(), RpcError> {
        let w = self.wire.lock().unwrap_or_else(|e| e.into_inner());
        let wanted = Some(self.model.as_str());
        if !w.acknowledged
            || current(response.get("configOptions")) != wanted
            || (w.newer.is_some() && current(w.newer.as_ref()) != wanted)
        {
            return Err(RpcError::invalid_params(format!(
                "OpenCode did not select {}",
                self.model
            )));
        }
        Ok(())
    }
}
