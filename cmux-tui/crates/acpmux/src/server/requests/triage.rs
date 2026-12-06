//! Idempotent handlers for `_acpmux/archive`, `_acpmux/snooze`, `_acpmux/settle`, and
//! `_acpmux/auto_settle`, split out of `requests.rs` and called behind `heap(...)` to keep
//! `dispatch_request` within Tokio's 2 MiB worker stack.

use serde_json::Value;

use crate::hub::Hub;
use crate::rpc::{RpcError, method};
use crate::server::session_key;

pub(super) async fn request(hub: &Hub, m: &str, params: &Value) -> Result<Value, RpcError> {
    hub.op_once
        .run(m, params, || async {
            let s = hub.resolve(session_key(params)?)?;
            let changed = match m {
                method::MUX_ARCHIVE => {
                    let archived =
                        params.get("archived").and_then(Value::as_bool).ok_or_else(|| {
                            RpcError::invalid_params("archived must be true or false")
                        })?;
                    // `hub/inactive_archive.rs`: nothing logged when nothing changes; an unarchive
                    // also drops a settled chat's reason (`hub/auto_settle.rs`).
                    if archived { hub.set_archived(&s, true, false)? } else { hub.unarchive(&s)? }
                }
                method::MUX_SNOOZE => {
                    let wake = params.get("wake").and_then(Value::as_bool) == Some(true)
                        || matches!(params.get("until"), Some(Value::Null));
                    if wake {
                        hub.unsnooze(&s, false)?
                    } else {
                        let until = if let Some(preset) = params.get("preset").and_then(Value::as_str) {
                            crate::hub::snooze::parse_snooze_target(preset, chrono::Local::now())
                                .map_err(|e| RpcError::invalid_params(&e))?
                        } else if let Some(val) = params.get("until") {
                            match val {
                                Value::Number(n) => {
                                    let ms = n.as_u64().ok_or_else(|| {
                                        RpcError::invalid_params(
                                            "until must be a positive Unix ms timestamp",
                                        )
                                    })?;
                                    if ms <= crate::store::now_ms() {
                                        return Err(RpcError::invalid_params(
                                            "snooze time must be in the future",
                                        ));
                                    }
                                    crate::hub::snooze::SnoozeUntil::AtMs(ms)
                                }
                                Value::String(spec) => crate::hub::snooze::parse_snooze_target(
                                    spec,
                                    chrono::Local::now(),
                                )
                                .map_err(|e| RpcError::invalid_params(&e))?,
                                _ => {
                                    return Err(RpcError::invalid_params(
                                        "until must be Unix ms, a preset string, \"needed\", or null",
                                    ));
                                }
                            }
                        } else {
                            crate::hub::snooze::parse_snooze_target("1h", chrono::Local::now())
                                .map_err(|e| RpcError::invalid_params(&e))?
                        };
                        hub.snooze(&s, until)?
                    }
                }
                method::MUX_SETTLE => {
                    let settled =
                        params.get("settled").and_then(Value::as_bool).ok_or_else(|| {
                            RpcError::invalid_params("settled must be true or false")
                        })?;
                    if settled { hub.settle_manual(&s)? } else { hub.unarchive(&s)? }
                }
                method::MUX_AUTO_SETTLE => {
                    let never = params.get("never").and_then(Value::as_bool).ok_or_else(|| {
                        RpcError::invalid_params("never must be true or false")
                    })?;
                    hub.set_auto_settle_override(&s, never)?
                }
                _ => return Err(RpcError::method_not_found(m)),
            };
            let mut summary = hub.session_summary(&s);
            if let Some(obj) = summary.as_object_mut() {
                obj.insert("changed".into(), Value::Bool(changed));
            }
            Ok(summary)
        })
        .await
}
