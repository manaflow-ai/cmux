//! Cached constant replies and scope op byte-level dispatch for [`crate::ops_bytes`].

use crate::errors::{self, Class};
use crate::handshake::Verdict;
use crate::idle;
use crate::latency;
use crate::ops::OpError;
use crate::ops_bytes::{BytesResult, decode_obj, decode_req, to_bytes, validate_json};
use crate::ops_de::{LenientOptStr, LenientOptU64};
use crate::retry::{BUSY_RETRY_CAP_NS, Preset};
use crate::scope::{Created, Failure, Scope};
use serde::{Deserialize, Serialize};
use std::borrow::Cow;
use std::collections::BTreeMap;
use std::sync::OnceLock;

pub(crate) fn cached_retry_policies() -> &'static [u8] {
    static BYTES: OnceLock<Vec<u8>> = OnceLock::new();
    BYTES.get_or_init(|| {
        #[derive(Serialize)]
        struct P {
            initial_ns: u64,
            keeps_trying: bool,
            maximum_ns: u64,
            socket_retries: i64,
            timed_retries: i64,
        }
        #[derive(Serialize)]
        struct R {
            busy_retry_cap_ns: u64,
            presets: BTreeMap<&'static str, P>,
        }
        let mut presets = BTreeMap::new();
        for preset in Preset::ALL {
            let p = preset.policy();
            presets.insert(
                preset.name(),
                P {
                    initial_ns: p.initial_ns,
                    keeps_trying: p.keeps_trying,
                    maximum_ns: p.maximum_ns,
                    socket_retries: p.socket_retries,
                    timed_retries: p.timed_retries,
                },
            );
        }
        serde_json::to_vec(&R { busy_retry_cap_ns: BUSY_RETRY_CAP_NS, presets }).unwrap_or_default()
    })
}

pub(crate) fn cached_error_classes() -> &'static [u8] {
    static BYTES: OnceLock<Vec<u8>> = OnceLock::new();
    BYTES.get_or_init(|| {
        #[derive(Serialize)]
        struct R {
            classes: BTreeMap<String, &'static [&'static str]>,
            kinds: &'static [&'static str],
        }
        let mut classes = BTreeMap::new();
        for class in Class::ALL {
            if let Ok(serde_json::Value::String(name)) = serde_json::to_value(class) {
                classes.insert(name, class.kinds());
            }
        }
        serde_json::to_vec(&R { classes, kinds: &errors::KINDS }).unwrap_or_default()
    })
}

pub(crate) fn cached_startup_policy() -> &'static [u8] {
    static BYTES: OnceLock<Vec<u8>> = OnceLock::new();
    BYTES.get_or_init(|| {
        #[derive(Serialize)]
        struct R {
            deadline_ms: u64,
        }
        serde_json::to_vec(&R { deadline_ms: errors::STARTUP_DEADLINE_MS }).unwrap_or_default()
    })
}

pub(crate) fn cached_owner_idle_policy() -> &'static [u8] {
    static BYTES: OnceLock<Vec<u8>> = OnceLock::new();
    BYTES.get_or_init(|| {
        #[derive(Serialize)]
        struct R {
            busy_client_kinds: [&'static str; 2],
            standard_call_seconds: f64,
        }
        serde_json::to_vec(&R {
            busy_client_kinds: idle::BUSY_CLIENT_KINDS,
            standard_call_seconds: idle::STANDARD_CALL_SECONDS,
        })
        .unwrap_or_default()
    })
}

pub(crate) fn cached_latency_bounds() -> &'static [u8] {
    static BYTES: OnceLock<Vec<u8>> = OnceLock::new();
    BYTES.get_or_init(|| {
        #[derive(Serialize)]
        struct R {
            bounds_us: Vec<u64>,
            bucket_count: usize,
        }
        serde_json::to_vec(&R {
            bounds_us: latency::bounds_us(),
            bucket_count: latency::BUCKET_COUNT,
        })
        .unwrap_or_default()
    })
}

/// Direct byte-level dispatch for `cmux_daemon_conn_scope_call`.
pub(crate) fn scope_call_bytes(scope: &mut Scope, op: &str, bytes: &[u8]) -> BytesResult {
    match op {
        "note" => {
            #[derive(Deserialize)]
            struct Req<'a> {
                #[serde(borrow)]
                stage: Cow<'a, str>,
                #[serde(default)]
                at_ms: LenientOptU64,
            }
            let r: Req<'_> = decode_req(bytes)?;
            scope.note(&r.stage, r.at_ms.0.unwrap_or(0));
            Ok(b"{}".to_vec())
        }
        "stage_log" => {
            validate_json(bytes)?;
            #[derive(Serialize)]
            struct Rep {
                log: Vec<String>,
            }
            to_bytes(&Rep { log: scope.stage_log() })
        }
        "begin" => {
            #[derive(Default, Deserialize)]
            struct Req<'a> {
                #[serde(default, borrow)]
                label: LenientOptStr<'a>,
                #[serde(default)]
                at_ms: LenientOptU64,
            }
            #[derive(Serialize)]
            struct Rep {
                ticket: Option<u64>,
            }
            let r: Req<'_> = decode_obj(bytes)?;
            to_bytes(&Rep { ticket: scope.begin(r.label.0.as_deref(), r.at_ms.0.unwrap_or(0)) })
        }
        "end" => {
            #[derive(Deserialize)]
            struct Req<'a> {
                ticket: u64,
                #[serde(default)]
                failure: Option<Failure>,
                #[serde(default, borrow)]
                label: LenientOptStr<'a>,
                #[serde(default)]
                at_ms: LenientOptU64,
            }
            let r: Req<'_> = decode_req(bytes)?;
            let idle = scope.end(r.ticket, r.failure, r.label.0.as_deref(), r.at_ms.0.unwrap_or(0));
            Ok(if idle {
                br#"{"became_idle":true}"#.to_vec()
            } else {
                br#"{"became_idle":false}"#.to_vec()
            })
        }
        "note_barrier" => {
            #[derive(Deserialize)]
            struct Req<'a> {
                sequence: u64,
                #[serde(borrow)]
                machine: Cow<'a, str>,
            }
            let r: Req<'_> = decode_req(bytes)?;
            scope.note_barrier(r.sequence, &r.machine);
            Ok(b"{}".to_vec())
        }
        "note_created" => {
            #[derive(Default, Deserialize)]
            struct Req {
                #[serde(default)]
                objects: Vec<Created>,
            }
            let r: Req = decode_obj(bytes)?;
            scope.note_created(r.objects);
            Ok(b"{}".to_vec())
        }
        "close" => {
            validate_json(bytes)?;
            scope.close();
            Ok(b"{}".to_vec())
        }
        "state" => {
            validate_json(bytes)?;
            #[derive(Serialize)]
            struct Rep<'a> {
                barriers: &'a BTreeMap<String, u64>,
                created: &'a [Created],
                failures: &'a [Failure],
                idle: bool,
                open: bool,
                ticket_count: u64,
            }
            to_bytes(&Rep {
                barriers: scope.barriers(),
                created: scope.created(),
                failures: scope.failures(),
                idle: scope.is_idle(),
                open: scope.is_open(),
                ticket_count: scope.ticket_count(),
            })
        }
        "next_mutation_id" => {
            validate_json(bytes)?;
            #[derive(Serialize)]
            struct Rep {
                id: Option<String>,
            }
            to_bytes(&Rep { id: scope.next_mutation_id() })
        }
        "next_derived" => {
            #[derive(Deserialize)]
            struct Req<'a> {
                #[serde(borrow)]
                kind: Cow<'a, str>,
            }
            #[derive(Serialize)]
            struct Rep {
                uuid: Option<String>,
            }
            let r: Req<'_> = decode_req(bytes)?;
            to_bytes(&Rep { uuid: scope.next_derived(&r.kind) })
        }
        _ => {
            validate_json(bytes)?;
            Err(OpError::Unknown)
        }
    }
}

pub(crate) fn verdict_bytes(verdict: &Verdict) -> BytesResult {
    match verdict {
        Verdict::Accept => Ok(br#"{"verdict":"accept"}"#.to_vec()),
        Verdict::WrongApp(app) => {
            #[derive(Serialize)]
            struct R<'a> {
                app: &'a str,
                verdict: &'static str,
            }
            to_bytes(&R { app, verdict: "wrong_app" })
        }
        Verdict::UnsupportedProtocol(protocol) => {
            #[derive(Serialize)]
            struct R {
                protocol: i64,
                update: &'static str,
                verdict: &'static str,
            }
            to_bytes(&R { protocol: *protocol, update: "daemon", verdict: "unsupported_protocol" })
        }
        Verdict::AppTooOld { min } => {
            #[derive(Serialize)]
            struct R {
                min_protocol: i64,
                update: &'static str,
                verdict: &'static str,
            }
            to_bytes(&R { min_protocol: *min, update: "app", verdict: "app_too_old" })
        }
        Verdict::MissingCapabilities(names) => {
            #[derive(Serialize)]
            struct R<'a> {
                names: &'a [String],
                verdict: &'static str,
            }
            to_bytes(&R { names, verdict: "missing_capabilities" })
        }
    }
}
