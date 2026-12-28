//! Daemon cloud link adapter (`MuxCloud`) for synced app storage (`cmux_tui_apps::apps::synced`).

use std::sync::{Arc, Weak};

use serde_json::Value;

use crate::cloud_conversations::{AppKvRow, CloudError, Target};
use cmux_tui_apps::apps::storage::PendingOp;
use cmux_tui_apps::apps::synced::{APPKV_CLIENT, AppKvCloud, SendError};

/// The daemon's cloud link as synced storage's [`AppKvCloud`].
pub(crate) struct MuxCloud {
    mux: Weak<crate::Mux>,
}

impl MuxCloud {
    pub(crate) fn new(mux: &Arc<crate::Mux>) -> Self {
        Self { mux: Arc::downgrade(mux) }
    }

    fn with<T>(
        &self,
        f: impl FnOnce(&crate::cloud_conversations::CloudConversations) -> T,
    ) -> Option<T> {
        let mux = self.mux.upgrade()?;
        mux.cloud_conversations().map(f)
    }
}

/// The revision the cloud gave a write: `value.revision` (or the row's).
fn revision_of(data: &Value) -> Option<u64> {
    let value = data.get("value")?;
    value.get("revision").or_else(|| value.pointer("/row/revision")).and_then(Value::as_u64)
}

impl AppKvCloud for MuxCloud {
    fn account(&self) -> Option<String> {
        self.with(|service| service.lease_account()).flatten()
    }

    fn send(&self, account: &str, op: &PendingOp) -> Result<Option<u64>, SendError> {
        let sent = self
            .with(|service| {
                service.appkv_op(account, &op.app, &op.key, op.value.as_ref(), &op.idempotency_key)
            })
            .ok_or_else(|| SendError::Retry("no cloud link".into()))?;
        match sent {
            Ok(data) => Ok(revision_of(&data)),
            Err(CloudError::Rejected { code, retryable: false, .. }) => {
                Err(SendError::Refused(code))
            }
            Err(CloudError::BadRequest(message)) => Err(SendError::Refused(message)),
            Err(error) => Err(SendError::Retry(error.to_string())),
        }
    }

    fn subscribe(&self) {
        self.with(|service| {
            let _ = service.subscribe(APPKV_CLIENT, Target::AppKv);
        });
    }

    fn unsubscribe(&self) {
        self.with(|service| service.unsubscribe(APPKV_CLIENT, &Target::AppKv));
    }

    fn resync(&self) {
        self.with(|service| service.resync(&Target::AppKv));
    }

    fn list(&self, after_revision: u64) -> Result<(Vec<AppKvRow>, Option<u64>, u64), SendError> {
        let listed = self
            .with(|service| service.appkv_list(after_revision, 500))
            .ok_or_else(|| SendError::Retry("no cloud link".into()))?
            .map_err(|error| SendError::Retry(error.to_string()))?;
        crate::cloud_conversations::appkv_list_page(&listed)
            .map_err(|error| SendError::Retry(error.to_string()))
    }
}
