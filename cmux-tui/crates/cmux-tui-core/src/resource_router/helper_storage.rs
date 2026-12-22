//! `helper_storage.open`, `helper_storage.write` and `helper_storage.delete`:
//! what helper apps save through cmux (`crate::helper_storage`). The
//! connection gate already refused anyone but the verified cmux app
//! (`server/origin_gate.rs`), which names the helper it verified.

use std::sync::Arc;

use serde_json::{Map, Value, json};

use super::{ParsedResourceRequest, ensure_session_route, optional_string, required_string};
use crate::helper_storage::Refusal;
use crate::resource::{ResourceError, ResourceOperation};
use crate::state::closed_history_query::{tab_can_come_back, tab_is_incognito};
use crate::{Mux, workspace_registry};

pub(super) fn dispatch(
    mux: &Arc<Mux>,
    request: ParsedResourceRequest,
) -> Result<Value, ResourceError> {
    ensure_session_route(mux, &request.selectors)?;
    let operation = request.envelope.operation;
    let refused = |refusal: Refusal| refuse(operation, refusal);
    let helper = required_string(&request.fields, "helper")?;
    let tab = optional_string(&request.fields, "tab")?;
    match operation {
        ResourceOperation::HelperStorageOpen => {
            let now = now_ms(operation)?;
            // Once a run, on the first helper that opens its storage.
            if let Err(refusal) = mux.helper_storage.sweep(now, |tab| mux.tab_can_come_back(tab)) {
                eprintln!("cmux: helper storage sweep failed: {}", refusal.message);
            }
            if let Some(tab) = &tab
                && mux.tab_is_incognito(tab)
            {
                return Err(refused(Refusal::new(
                    "incognito",
                    "nothing is kept for a tab of an incognito workspace",
                )));
            }
            let contents = mux.helper_storage.open(helper, tab.as_deref(), now).map_err(refused)?;
            Ok(json!({"values": contents.values, "directory": contents.directory}))
        }
        ResourceOperation::HelperStorageWrite => {
            let changes = changes(&request.fields)?;
            mux.helper_storage.write(helper, tab.as_deref(), changes).map_err(refused)?;
            Ok(done(mux))
        }
        ResourceOperation::HelperStorageDelete => {
            mux.helper_storage.delete(helper).map_err(refused)?;
            Ok(done(mux))
        }
        operation => Err(ResourceError::operation_failed(
            operation.wire_name(),
            "helper storage router received an operation it does not own",
            json!({}),
        )),
    }
}

fn changes(fields: &Map<String, Value>) -> Result<&Map<String, Value>, ResourceError> {
    fields.get("changes").and_then(Value::as_object).ok_or_else(|| {
        ResourceError::validation_invalid(Some("changes"), "changes must be an object")
    })
}

/// The storage is not the registry's: revision 0.
fn done(mux: &Mux) -> Value {
    let (_, generation) = mux.registry_identity();
    json!({"value": {}, "generation": generation, "revision": "0", "replayed": false})
}

fn now_ms(operation: ResourceOperation) -> Result<i64, ResourceError> {
    workspace_registry::unix_epoch_ms().ok().and_then(|now| i64::try_from(now).ok()).ok_or_else(
        || {
            ResourceError::operation_failed(
                operation.wire_name(),
                "the system clock cannot be read",
                json!({"reason": "storage_failed"}),
            )
        },
    )
}

fn refuse(operation: ResourceOperation, refusal: Refusal) -> ResourceError {
    match refusal.reason {
        "helper_invalid" => ResourceError::validation_invalid(Some("helper"), refusal.message),
        "tab_invalid" => ResourceError::validation_invalid(Some("tab"), refusal.message),
        reason => ResourceError::operation_failed(
            operation.wire_name(),
            refusal.message,
            json!({"reason": reason}),
        ),
    }
}

impl Mux {
    /// Whether `tab` is open, or its closed or stashed record can reopen it.
    pub(crate) fn tab_can_come_back(&self, tab: &str) -> anyhow::Result<bool> {
        self.read_registry_state(|connection| tab_can_come_back(connection, tab))
    }

    /// Whether `tab` is open in an incognito workspace. An unreadable registry
    /// says yes: nothing is then kept that should not be.
    fn tab_is_incognito(&self, tab: &str) -> bool {
        self.read_registry_state(|connection| tab_is_incognito(connection, tab)).unwrap_or(true)
    }

    /// `closed.delete` removed the records of `tabs`: what helper apps saved
    /// for those nothing can bring back ends with them. A failure leaves the
    /// rest to the sweep.
    pub(crate) fn retire_helper_storage(&self, tabs: &[String]) {
        let reachable = |tab: &str| self.tab_can_come_back(tab);
        if let Err(refusal) = self.helper_storage.retire(tabs, reachable) {
            eprintln!("cmux: helper storage of closed tabs was kept: {}", refusal.message);
        }
    }
}
