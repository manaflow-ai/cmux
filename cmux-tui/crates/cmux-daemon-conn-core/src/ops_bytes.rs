//! Direct byte-level JSON op dispatch for [`crate::ffi`].
//!
//! Avoids constructing intermediate `serde_json::Value` DOM trees on both
//! request decode and reply encode while matching [`crate::ops::call`] and
//! [`crate::ops::scope_call`] byte-for-byte.

use crate::compat::{self, Compatibility, Refusal};
use crate::errors::{self, StartupState};
use crate::handshake;
use crate::identity::Identity;
use crate::idle;
use crate::latency;
use crate::offline::{self, Disposition, Held};
use crate::ops::OpError;
use crate::ops_de::{
    LenientBool, LenientOptF64, LenientOptStr, LenientOptU64, StreamingClients,
    StreamingConversations, StreamingLayoutCaps, StreamingTypingSnapshot, opt_strings,
};
use crate::ops_scope_bytes::{
    cached_error_classes, cached_latency_bounds, cached_owner_idle_policy, cached_retry_policies,
    cached_startup_policy,
};
pub(crate) use crate::ops_scope_bytes::{scope_call_bytes, verdict_bytes};
use crate::retry::{CmuxRetryPacer, CmuxRetryPolicy};
use crate::scope;
use serde::de::IgnoredAny;
use serde::{Deserialize, Serialize};
use std::borrow::Cow;
use std::collections::BTreeSet;

pub(crate) type BytesResult = Result<Vec<u8>, OpError>;

fn invalid(what: &str) -> OpError {
    OpError::Invalid(what.to_string())
}

pub(crate) fn to_bytes(value: &impl Serialize) -> BytesResult {
    serde_json::to_vec(value).map_err(|e| OpError::Invalid(e.to_string()))
}

pub(crate) fn validate_json(bytes: &[u8]) -> Result<(), OpError> {
    serde_json::from_slice::<IgnoredAny>(bytes)
        .map(|_| ())
        .map_err(|e| OpError::Invalid(e.to_string()))
}

fn is_json_object(bytes: &[u8]) -> bool {
    bytes.iter().find(|b| !b.is_ascii_whitespace()) == Some(&b'{')
}

pub(crate) fn decode_req<'a, T: Deserialize<'a>>(bytes: &'a [u8]) -> Result<T, OpError> {
    serde_json::from_slice::<T>(bytes).map_err(|e| OpError::Invalid(e.to_string()))
}

pub(crate) fn decode_obj<'a, T: Deserialize<'a> + Default>(bytes: &'a [u8]) -> Result<T, OpError> {
    if is_json_object(bytes) {
        decode_req(bytes)
    } else {
        validate_json(bytes)?;
        Ok(T::default())
    }
}

fn resolve_identity(
    reply: LenientOptStr<'_>,
    id: Option<Identity>,
    key: &str,
) -> Result<Identity, OpError> {
    if let Some(line) = reply.0 {
        return Identity::from_reply(&line).map_err(OpError::Invalid);
    }
    id.ok_or_else(|| invalid(key))
}

/// Direct byte-level dispatch for `cmux_daemon_conn_call`.
pub(crate) fn call_bytes(op: &str, bytes: &[u8]) -> BytesResult {
    match op {
        "retry_policies" => {
            validate_json(bytes)?;
            Ok(cached_retry_policies().to_vec())
        }
        "retry_wait" => {
            #[derive(Deserialize)]
            struct Req {
                timed_retries: i64,
                socket_retries: i64,
                failures: i64,
                socket_failures: i64,
                #[serde(default)]
                keeps_trying: LenientBool<false>,
                #[serde(default)]
                busy_refusal: LenientBool<false>,
            }
            #[derive(Serialize)]
            struct Rep {
                reason: Option<&'static str>,
                state: &'static str,
            }
            let r: Req = decode_req(bytes)?;
            let mut pacer = CmuxRetryPacer::new(CmuxRetryPolicy::new(
                1,
                1,
                r.timed_retries,
                r.socket_retries,
                r.keeps_trying.0,
            ));
            pacer.failures = r.failures;
            pacer.socket_failures = r.socket_failures;
            pacer.busy_refusal = r.busy_refusal.0;
            let wait = pacer.wait();
            to_bytes(&Rep { reason: wait.reason(), state: wait.state() })
        }
        "handshake_verdict" => {
            #[derive(Deserialize)]
            struct Req<'a> {
                #[serde(default, borrow)]
                identity_reply: LenientOptStr<'a>,
                #[serde(default)]
                identity: Option<Identity>,
                #[serde(default, deserialize_with = "opt_strings")]
                required: Vec<String>,
            }
            let r: Req<'_> = decode_req(bytes)?;
            let id = resolve_identity(r.identity_reply, r.identity, "identity")?;
            verdict_bytes(&handshake::verdict(&id, &r.required))
        }
        "page_relay_verdict" => {
            #[derive(Deserialize)]
            struct Req<'a> {
                #[serde(default, borrow)]
                identity_reply: LenientOptStr<'a>,
                #[serde(default)]
                identity: Option<Identity>,
                #[serde(default, borrow)]
                page: LenientOptStr<'a>,
            }
            #[derive(Serialize)]
            struct Accept<'a> {
                page: Option<&'a str>,
                verdict: &'static str,
            }
            let r: Req<'_> = decode_req(bytes)?;
            let id = resolve_identity(r.identity_reply, r.identity, "identity")?;
            match handshake::page_relay_verdict(&id, r.page.0.as_deref()) {
                Ok(page) => to_bytes(&Accept { page: page.as_deref(), verdict: "accept" }),
                Err(refusal) => verdict_bytes(&refusal),
            }
        }
        "serves_machine_metadata" => {
            #[derive(Deserialize)]
            struct Req<'a> {
                #[serde(default, borrow)]
                identity_reply: LenientOptStr<'a>,
                #[serde(default)]
                identity: Option<Identity>,
            }
            let r: Req<'_> = decode_req(bytes)?;
            let id = resolve_identity(r.identity_reply, r.identity, "identity")?;
            Ok(if handshake::serves_machine_metadata(&id) {
                br#"{"serves":true}"#.to_vec()
            } else {
                br#"{"serves":false}"#.to_vec()
            })
        }
        "metadata_fenced" => {
            #[derive(Deserialize)]
            struct Req<'a> {
                #[serde(default, borrow)]
                first_reply: LenientOptStr<'a>,
                #[serde(default)]
                first: Option<Identity>,
                #[serde(default, borrow)]
                enriched_reply: LenientOptStr<'a>,
                #[serde(default)]
                enriched: Option<Identity>,
            }
            let r: Req<'_> = decode_req(bytes)?;
            let first = resolve_identity(r.first_reply, r.first, "first")?;
            let enriched = resolve_identity(r.enriched_reply, r.enriched, "enriched")?;
            Ok(if handshake::metadata_fenced(&first, &enriched) {
                br#"{"fenced":true}"#.to_vec()
            } else {
                br#"{"fenced":false}"#.to_vec()
            })
        }
        "handshake_capabilities" => {
            #[derive(Default, Deserialize)]
            struct Req {
                #[serde(default, deserialize_with = "opt_strings")]
                advertised: Vec<String>,
                #[serde(default)]
                resolves_shell_integration: LenientBool<false>,
                #[serde(default)]
                echoes_placement_shift: LenientBool<false>,
            }
            #[derive(Serialize)]
            struct Rep {
                capabilities: Vec<String>,
            }
            let r: Req = decode_obj(bytes)?;
            to_bytes(&Rep {
                capabilities: handshake::handshake_capabilities(
                    &r.advertised,
                    r.resolves_shell_integration.0,
                    r.echoes_placement_shift.0,
                ),
            })
        }
        "compatibility" => {
            #[derive(Deserialize)]
            struct Req<'a> {
                #[serde(default, borrow)]
                identity_reply: LenientOptStr<'a>,
                #[serde(default)]
                identity: Option<Identity>,
                #[serde(default, deserialize_with = "opt_strings")]
                required: Vec<String>,
                #[serde(default, deserialize_with = "opt_strings")]
                optional: Vec<String>,
                #[serde(default, deserialize_with = "opt_strings")]
                not_needed: Vec<String>,
            }
            let r: Req<'_> = decode_req(bytes)?;
            let id = resolve_identity(r.identity_reply, r.identity, "identity")?;
            let not_needed: BTreeSet<String> = r.not_needed.into_iter().collect();
            to_bytes(&compat::of_identity(&id, &r.required, &r.optional, &not_needed))
        }
        "compatibility_refusal" => {
            #[derive(Deserialize)]
            struct Req<'a> {
                #[serde(borrow)]
                kind: Cow<'a, str>,
                #[serde(default, deserialize_with = "opt_strings")]
                names: Vec<String>,
                #[serde(default)]
                protocol: Option<i64>,
                #[serde(default)]
                min_protocol: Option<i64>,
                #[serde(default, borrow)]
                app: LenientOptStr<'a>,
            }
            #[derive(Serialize)]
            struct Rep {
                compatibility: Option<Compatibility>,
            }
            let r: Req<'_> = decode_req(bytes)?;
            let refusal = match r.kind.as_ref() {
                "missingCapabilities" => Refusal::MissingCapabilities(r.names),
                "unsupportedProtocol" => {
                    Refusal::UnsupportedProtocol(r.protocol.ok_or_else(|| invalid("protocol"))?)
                }
                "appTooOld" => Refusal::AppTooOld {
                    min: r.min_protocol.ok_or_else(|| invalid("min_protocol"))?,
                },
                "wrongApp" => {
                    Refusal::WrongApp(r.app.0.ok_or_else(|| invalid("app"))?.into_owned())
                }
                _ => return Ok(br#"{"compatibility":null}"#.to_vec()),
            };
            to_bytes(&Rep { compatibility: Some(compat::of_refusal(&refusal)) })
        }
        "version_label" => {
            #[derive(Default, Deserialize)]
            struct Req<'a> {
                #[serde(default, borrow)]
                version: LenientOptStr<'a>,
                #[serde(default, borrow)]
                build_commit: LenientOptStr<'a>,
            }
            #[derive(Serialize)]
            struct Rep {
                label: String,
            }
            let r: Req<'_> = decode_obj(bytes)?;
            to_bytes(&Rep {
                label: compat::version_label(
                    r.version.0.as_deref().unwrap_or_default(),
                    r.build_commit.0.as_deref(),
                ),
            })
        }
        "error_classes" => {
            validate_json(bytes)?;
            Ok(cached_error_classes().to_vec())
        }
        "startup_failure" => {
            #[derive(Deserialize)]
            struct Req<'a> {
                #[serde(borrow)]
                kind: Cow<'a, str>,
                #[serde(default)]
                busy_refusal: LenientBool<false>,
            }
            let r: Req<'_> = decode_req(bytes)?;
            to_bytes(&errors::startup_failure(&r.kind, r.busy_refusal.0))
        }
        "shows_failure" => {
            #[derive(Deserialize)]
            struct Req<'a> {
                #[serde(borrow)]
                state: Cow<'a, str>,
                #[serde(borrow)]
                kind: Cow<'a, str>,
                #[serde(default)]
                retries: LenientBool<false>,
            }
            let r: Req<'_> = decode_req(bytes)?;
            let state = StartupState::from_name(&r.state).ok_or_else(|| invalid("state"))?;
            Ok(if errors::shows_failure(state, &r.kind, r.retries.0) {
                br#"{"shows":true}"#.to_vec()
            } else {
                br#"{"shows":false}"#.to_vec()
            })
        }
        "startup_policy" => {
            validate_json(bytes)?;
            Ok(cached_startup_policy().to_vec())
        }
        "owner_idle_policy" => {
            validate_json(bytes)?;
            Ok(cached_owner_idle_policy().to_vec())
        }
        "owner_idle_clients" => {
            #[derive(Default, Deserialize)]
            struct Req {
                #[serde(default)]
                clients: StreamingClients,
                #[serde(default)]
                call_seconds: LenientOptF64,
            }
            #[derive(Serialize)]
            struct CallRep {
                busy: bool,
                call_seconds: f64,
            }
            let r: Req = decode_obj(bytes)?;
            if r.clients.busy {
                return Ok(br#"{"busy":true}"#.to_vec());
            }
            let cs = r.call_seconds.0.unwrap_or(idle::STANDARD_CALL_SECONDS);
            let wait = r.clients.min_connected.map_or(0.0, |m| (cs - m).max(0.0));
            to_bytes(&CallRep { busy: false, call_seconds: wait })
        }
        "owner_idle_conversations" => {
            #[derive(Default, Deserialize)]
            struct Req {
                #[serde(default)]
                conversations: StreamingConversations,
            }
            #[derive(Serialize)]
            struct Rep {
                busy: bool,
                ids: Vec<String>,
            }
            let r: Req = decode_obj(bytes)?;
            match r.conversations.0 {
                Some(ids) => to_bytes(&Rep { busy: false, ids }),
                None => Ok(br#"{"busy":true}"#.to_vec()),
            }
        }
        "owner_idle_typing" => {
            #[derive(Default, Deserialize)]
            struct Req {
                #[serde(default)]
                snapshot: StreamingTypingSnapshot,
            }
            let r: Req = decode_obj(bytes)?;
            Ok(if r.snapshot.0 {
                br#"{"idle":true}"#.to_vec()
            } else {
                br#"{"idle":false}"#.to_vec()
            })
        }
        "may_end_busy" => {
            #[derive(Deserialize)]
            struct Req<'a> {
                #[serde(borrow)]
                kind: Cow<'a, str>,
                #[serde(default, borrow)]
                name: LenientOptStr<'a>,
            }
            let r: Req<'_> = decode_req(bytes)?;
            let may = idle::may_end_busy(&r.kind, r.name.0.as_deref());
            Ok(if may { br#"{"may":true}"#.to_vec() } else { br#"{"may":false}"#.to_vec() })
        }
        "latency_bounds" => {
            validate_json(bytes)?;
            Ok(cached_latency_bounds().to_vec())
        }
        "latency_bucket" => {
            #[derive(Deserialize)]
            struct Req {
                us: u64,
            }
            #[derive(Serialize)]
            struct Rep {
                bucket: usize,
            }
            let r: Req = decode_req(bytes)?;
            to_bytes(&Rep { bucket: latency::bucket(r.us) })
        }
        "latency_percentile" => {
            #[derive(Deserialize)]
            struct Req {
                counts: Vec<u64>,
                max_us: u64,
                percent: u64,
            }
            #[derive(Serialize)]
            struct Rep {
                us: Option<u64>,
            }
            let r: Req = decode_req(bytes)?;
            to_bytes(&Rep { us: latency::percentile_us(&r.counts, r.max_us, r.percent) })
        }
        "derived_uuid" => {
            #[derive(Deserialize)]
            struct Req<'a> {
                #[serde(borrow)]
                key: Cow<'a, str>,
                #[serde(borrow)]
                kind: Cow<'a, str>,
                ordinal: u64,
            }
            #[derive(Serialize)]
            struct Rep {
                uuid: String,
            }
            let r: Req<'_> = decode_req(bytes)?;
            to_bytes(&Rep { uuid: scope::derived_uuid(&r.key, &r.kind, r.ordinal) })
        }
        "offline_intent_disposition" => {
            #[derive(Deserialize)]
            struct Req<'a> {
                #[serde(borrow)]
                kind: Cow<'a, str>,
                #[serde(default)]
                answering: LenientBool<true>,
            }
            #[derive(Serialize)]
            struct Rep {
                bound_ms: u64,
                disposition: Disposition,
                sent: bool,
            }
            let r: Req<'_> = decode_req(bytes)?;
            to_bytes(&Rep {
                bound_ms: offline::HOLD_BOUND_MS,
                disposition: offline::disposition(&r.kind, r.answering.0),
                sent: offline::maybe_sent(&r.kind),
            })
        }
        "offline_intent_sweep" => {
            #[derive(Deserialize)]
            struct Req {
                #[serde(default)]
                held: Vec<Held>,
                #[serde(default)]
                bound_ms: LenientOptU64,
                now_ms: u64,
                #[serde(default)]
                reachable: LenientBool<false>,
            }
            let r: Req = decode_req(bytes)?;
            let bound_ms = r.bound_ms.0.unwrap_or(offline::HOLD_BOUND_MS);
            to_bytes(&offline::sweep(&r.held, r.now_ms, r.reachable.0, bound_ms))
        }
        "offline_intent_requeue" => {
            #[derive(Deserialize)]
            struct Req<'a> {
                held: Held,
                #[serde(borrow)]
                kind: Cow<'a, str>,
            }
            let r: Req<'_> = decode_req(bytes)?;
            to_bytes(&offline::requeue(&r.held, &r.kind))
        }
        "offline_intent_text" => {
            #[derive(Deserialize)]
            struct Req<'a> {
                #[serde(borrow)]
                action: Cow<'a, str>,
                #[serde(default, borrow)]
                name: LenientOptStr<'a>,
            }
            let r: Req<'_> = decode_req(bytes)?;
            to_bytes(&offline::text(&r.action, r.name.0.as_deref().unwrap_or_default()))
        }
        "session_ending_keeps_layout" => {
            #[derive(Default, Deserialize)]
            struct Req {
                #[serde(default)]
                capabilities: StreamingLayoutCaps,
                #[serde(default)]
                keeping_layout: LenientBool<false>,
                #[serde(default)]
                deleting_workspaces: LenientBool<false>,
            }
            let r: Req = decode_obj(bytes)?;
            let keeps = r.keeping_layout.0 && !r.deleting_workspaces.0 && r.capabilities.0;
            Ok(if keeps { br#"{"keeps":true}"#.to_vec() } else { br#"{"keeps":false}"#.to_vec() })
        }
        _ => {
            validate_json(bytes)?;
            Err(OpError::Unknown)
        }
    }
}

#[cfg(test)]
#[path = "ops_bytes_tests.rs"]
mod tests;
