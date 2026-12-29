//! The app's `mobile_host` requests: one JSON object tagged by `op`, answered with one JSON object.

use crate::credentials::{Credentials, Issued, Kind, Request};
use crate::{dev_auto_approve, pairing_seed, record_name};
use serde::ser::SerializeMap;
use serde::{Deserialize, Serialize, Serializer};
use serde_json::Value;
use std::collections::{BTreeMap, BTreeSet};

/// A request that does not decode.
#[derive(Debug)]
pub struct Error(serde_json::Error);

impl std::fmt::Display for Error {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(formatter, "mobile_host request: {}", self.0)
    }
}

impl std::error::Error for Error {}

#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "snake_case")]
enum Op {
    /// One event of a phone credentials state (`state` absent: a fresh one).
    Credentials {
        #[serde(default)]
        state: Option<Credentials>,
        ids: i64,
        event: Event,
    },
    #[serde(rename_all = "camelCase")]
    PairingSeedTrusts {
        seed: Option<String>,
        request: pairing_seed::SeedRequest,
    },
    #[serde(rename_all = "camelCase")]
    DevAutoApprove {
        kind: String,
        bundle_id: Option<String>,
        tag: Option<String>,
        approve_first: Option<String>,
        debug_build: bool,
    },
    #[serde(rename_all = "camelCase")]
    DevRequest {
        kind: String,
        bundle_id: Option<String>,
        mac_dev_tag: Option<String>,
        auto_tag: Option<String>,
        #[serde(default)]
        paired_user_id: String,
        account_user_id: Option<String>,
    },
    RecordName {
        id: String,
    },
}

#[derive(Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
enum Event {
    Update { paired: BTreeSet<String>, listed: Option<BTreeSet<String>> },
    Connected,
    Disconnected,
    Reply { id: i64, message: Value },
}

struct RequestRef<'a>(&'a Request);

impl Serialize for RequestRef<'_> {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        #[derive(Serialize)]
        struct EmptyParams {}

        #[derive(Serialize)]
        struct IssueParams {
            name: String,
            role: &'static str,
        }

        #[derive(Serialize)]
        struct RevokeParams<'a> {
            id: &'a str,
        }

        match &self.0.kind {
            Kind::List => {
                let mut map = serializer.serialize_map(Some(4))?;
                map.serialize_entry("id", &self.0.id)?;
                map.serialize_entry("method", self.0.method())?;
                map.serialize_entry("params", &EmptyParams {})?;
                map.serialize_entry("kind", "list")?;
                map.end()
            }
            Kind::Issue { phone } => {
                let mut map = serializer.serialize_map(Some(5))?;
                map.serialize_entry("id", &self.0.id)?;
                map.serialize_entry("method", self.0.method())?;
                map.serialize_entry(
                    "params",
                    &IssueParams { name: record_name::acpmux_record_name(phone), role: "phone" },
                )?;
                map.serialize_entry("kind", "issue")?;
                map.serialize_entry("phone", phone)?;
                map.end()
            }
            Kind::Revoke { record } => {
                let mut map = serializer.serialize_map(Some(5))?;
                map.serialize_entry("id", &self.0.id)?;
                map.serialize_entry("method", self.0.method())?;
                map.serialize_entry("params", &RevokeParams { id: record })?;
                map.serialize_entry("kind", "revoke")?;
                map.serialize_entry("record", record)?;
                map.end()
            }
        }
    }
}

struct RequestsSliceRef<'a>(&'a [Request]);

impl Serialize for RequestsSliceRef<'_> {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.collect_seq(self.0.iter().map(RequestRef))
    }
}

struct TokensMapRef<'a>(&'a BTreeMap<String, Issued>);

impl Serialize for TokensMapRef<'_> {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let mut map = serializer.serialize_map(Some(self.0.len()))?;
        for (phone, issued) in self.0 {
            map.serialize_entry(phone, &issued.token)?;
        }
        map.end()
    }
}

/// Answers one `mobile_host` request.
pub fn respond(request: &[u8]) -> Result<Vec<u8>, Error> {
    let op: Op = serde_json::from_slice(request).map_err(Error)?;
    match op {
        Op::Credentials { state, mut ids, event } => {
            #[derive(Serialize)]
            #[serde(rename_all = "camelCase")]
            struct CredentialsReply<'a> {
                requests: Option<RequestsSliceRef<'a>>,
                ids: i64,
                tokens: TokensMapRef<'a>,
                needs_connection: bool,
                refused: bool,
                ending: &'a BTreeSet<String>,
                state: &'a Credentials,
            }

            let mut state = state.unwrap_or_default();
            let requests: Option<Vec<Request>> = match event {
                Event::Update { paired, listed } => Some(state.update(paired, listed, &mut ids)),
                Event::Connected => Some(state.connected(&mut ids)),
                Event::Disconnected => {
                    state.disconnected();
                    Some(Vec::new())
                }
                Event::Reply { id, message } => state.reply(id, &message, &mut ids),
            };
            let reply = CredentialsReply {
                requests: requests.as_deref().map(RequestsSliceRef),
                ids,
                tokens: TokensMapRef(state.issued_map()),
                needs_connection: state.needs_connection(),
                refused: state.refused,
                ending: &state.ending,
                state: &state,
            };
            serde_json::to_vec(&reply).map_err(Error)
        }
        Op::PairingSeedTrusts { seed, request } => {
            #[derive(Serialize)]
            struct TrustsReply {
                trusts: bool,
            }
            serde_json::to_vec(&TrustsReply {
                trusts: pairing_seed::trusts(seed.as_deref(), &request),
            })
            .map_err(Error)
        }
        Op::DevAutoApprove { kind, bundle_id, tag, approve_first, debug_build } => {
            #[derive(Serialize)]
            #[serde(rename_all = "camelCase")]
            struct DevAutoApproveReply<'a> {
                tag: Option<&'a str>,
                dev_tag: Option<&'a str>,
            }
            let dev_tag = dev_auto_approve::dev_tag(&kind, bundle_id.as_deref(), tag.as_deref());
            let auto_tag = if !debug_build || approve_first.as_deref() == Some("1") {
                None
            } else {
                dev_tag.as_deref()
            };
            serde_json::to_vec(&DevAutoApproveReply { tag: auto_tag, dev_tag: dev_tag.as_deref() })
                .map_err(Error)
        }
        Op::DevRequest {
            kind,
            bundle_id,
            mac_dev_tag,
            auto_tag,
            paired_user_id,
            account_user_id,
        } => {
            #[derive(Serialize)]
            #[serde(rename_all = "camelCase")]
            struct DevRequestReply<'a> {
                phone_tag: Option<&'a str>,
                asks_quietly: bool,
                approves: bool,
            }
            let phone_tag = dev_auto_approve::phone_tag(&kind, bundle_id.as_deref());
            let asks_quietly = dev_auto_approve::asks_quietly_for_tag(
                phone_tag.as_deref(),
                mac_dev_tag.as_deref(),
            );
            let approves = dev_auto_approve::approves_for_tag(
                phone_tag.as_deref(),
                auto_tag.as_deref(),
                &paired_user_id,
                account_user_id.as_deref(),
            );
            serde_json::to_vec(&DevRequestReply {
                phone_tag: phone_tag.as_deref(),
                asks_quietly,
                approves,
            })
            .map_err(Error)
        }
        Op::RecordName { id } => {
            #[derive(Serialize)]
            struct RecordNameReply {
                name: String,
            }
            serde_json::to_vec(&RecordNameReply { name: record_name::acpmux_record_name(&id) })
                .map_err(Error)
        }
    }
}
