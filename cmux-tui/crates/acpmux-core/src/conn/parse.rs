//! Single-pass request classification and zero-DOM identifier validation.

use super::{Class, ConnError};
use crate::wire::{Frame, FrameError, FrameKind, Request};

pub(super) struct PendingFrame {
    pub(super) frame: Frame,
    pub(super) class: Class,
    pub(super) parsed: Option<Result<Request, ConnError>>,
}

impl PendingFrame {
    pub(super) fn parse(frame: Frame) -> Self {
        if frame.kind != FrameKind::Request {
            return Self {
                frame,
                class: Class::Other,
                parsed: Some(Err(ConnError::InvalidRequest("unknown request kind".into()))),
            };
        }
        let parsed = validate_identifiers_bytes(frame.payload())
            .and_then(|()| frame.decode_json::<Request>().map_err(ConnError::from));
        let class = match &parsed {
            Ok(request) => classify_request(request),
            Err(_) => classify_raw(frame.payload()),
        };
        Self { frame, class, parsed: Some(parsed) }
    }

    pub(super) fn is_known_control(&self, state: &super::ConnectionState) -> bool {
        // A sid the connection ended itself is known too: its late credit or unsub is answered
        // with nothing, so it needs no reply room either.
        let known = |sid: &str| state.subscriptions.contains_key(sid) || state.ended_here(sid);
        match self.parsed.as_ref() {
            Some(Ok(Request::Credit(credit))) => known(&credit.sid),
            Some(Ok(Request::Unsub(unsub))) => known(&unsub.sid),
            _ => false,
        }
    }
}

pub(super) fn classify_request(request: &Request) -> Class {
    match request {
        Request::Page(page) if page.stream.as_str().starts_with("chat:") => Class::Later,
        Request::Blob(blob) if blob.stream.as_str().starts_with("chat:") => Class::Later,
        Request::Page(page) if page.stream.as_str() == "list" => {
            let filter_other = page
                .filter
                .as_ref()
                .and_then(|f| f.origin.as_deref())
                .is_some_and(|o| o != "local");
            let key_other = page.keys.as_ref().is_some_and(|keys| {
                keys.iter().any(|key| match key {
                    crate::wire::PageKey::Summary(k) => k.origin != "local",
                    crate::wire::PageKey::Folder(k) => k.origin != "local",
                })
            });
            if filter_other || key_other { Class::Relayed } else { Class::Other }
        }
        _ => Class::Other,
    }
}

pub(super) fn classify_raw(payload: &[u8]) -> Class {
    #[derive(serde::Deserialize)]
    struct Head<'a> {
        #[serde(borrow)]
        method: std::borrow::Cow<'a, str>,
        #[serde(borrow, default)]
        params: Option<Params<'a>>,
    }
    #[derive(serde::Deserialize)]
    struct Params<'a> {
        #[serde(borrow, default)]
        stream: Option<std::borrow::Cow<'a, str>>,
        #[serde(borrow, default)]
        filter: Option<&'a serde_json::value::RawValue>,
        #[serde(borrow, default)]
        keys: Option<&'a serde_json::value::RawValue>,
    }
    #[derive(serde::Deserialize)]
    struct Named<'a> {
        #[serde(borrow, default)]
        origin: Option<std::borrow::Cow<'a, str>>,
    }
    let other = |named: &Named<'_>| named.origin.as_deref().is_some_and(|origin| origin != "local");
    let Ok(head) = serde_json::from_slice::<Head<'_>>(payload) else { return Class::Other };
    let Some(params) = head.params else { return Class::Other };
    match (head.method.as_ref(), params.stream.as_deref()) {
        ("page" | "blob", Some(stream)) if stream.starts_with("chat:") => Class::Later,
        ("page", Some("list"))
            if params.filter.is_some_and(|filter| {
                serde_json::from_str::<Named<'_>>(filter.get()).is_ok_and(|named| other(&named))
            }) || params.keys.is_some_and(|keys| {
                serde_json::from_str::<Vec<Named<'_>>>(keys.get())
                    .is_ok_and(|keys| keys.iter().any(other))
            }) =>
        {
            Class::Relayed
        }
        _ => Class::Other,
    }
}

/// Checks `/id`, `/params/sid`, and `/params/id` string lengths without allocating a JSON DOM.
pub(super) fn validate_identifiers_bytes(payload: &[u8]) -> Result<(), ConnError> {
    // A decoded JSON string is never longer in UTF-8 bytes than its source JSON encoding.
    if payload.len() <= 256 {
        return Ok(());
    }
    struct MaybeStr(bool);
    impl<'de> serde::Deserialize<'de> for MaybeStr {
        fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
            struct Visitor;
            impl<'de> serde::de::Visitor<'de> for Visitor {
                type Value = MaybeStr;
                fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                    f.write_str("any JSON value")
                }
                fn visit_str<E>(self, v: &str) -> Result<Self::Value, E> {
                    Ok(MaybeStr(crate::wire::identifier_fits(v)))
                }
                fn visit_bool<E>(self, _: bool) -> Result<Self::Value, E> {
                    Ok(MaybeStr(true))
                }
                fn visit_i64<E>(self, _: i64) -> Result<Self::Value, E> {
                    Ok(MaybeStr(true))
                }
                fn visit_u64<E>(self, _: u64) -> Result<Self::Value, E> {
                    Ok(MaybeStr(true))
                }
                fn visit_f64<E>(self, _: f64) -> Result<Self::Value, E> {
                    Ok(MaybeStr(true))
                }
                fn visit_unit<E>(self) -> Result<Self::Value, E> {
                    Ok(MaybeStr(true))
                }
                fn visit_none<E>(self) -> Result<Self::Value, E> {
                    Ok(MaybeStr(true))
                }
                fn visit_seq<A: serde::de::SeqAccess<'de>>(
                    self,
                    mut seq: A,
                ) -> Result<Self::Value, A::Error> {
                    while seq.next_element::<serde::de::IgnoredAny>()?.is_some() {}
                    Ok(MaybeStr(true))
                }
                fn visit_map<A: serde::de::MapAccess<'de>>(
                    self,
                    mut map: A,
                ) -> Result<Self::Value, A::Error> {
                    while map
                        .next_entry::<serde::de::IgnoredAny, serde::de::IgnoredAny>()?
                        .is_some()
                    {}
                    Ok(MaybeStr(true))
                }
            }
            deserializer.deserialize_any(Visitor)
        }
    }
    #[derive(serde::Deserialize)]
    struct ParamsId {
        #[serde(default)]
        sid: Option<MaybeStr>,
        #[serde(default)]
        id: Option<MaybeStr>,
    }
    #[derive(serde::Deserialize)]
    struct HeadId {
        #[serde(default)]
        id: Option<MaybeStr>,
        #[serde(default)]
        params: Option<ParamsId>,
    }
    let head: HeadId = serde_json::from_slice(payload).map_err(FrameError::Decode)?;
    let ok = head.id.as_ref().is_none_or(|m| m.0)
        && head.params.as_ref().is_none_or(|p| {
            p.sid.as_ref().is_none_or(|m| m.0) && p.id.as_ref().is_none_or(|m| m.0)
        });
    if ok { Ok(()) } else { Err(ConnError::IdentifierTooLong) }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::conn::ConnectionState;
    use crate::wire::Cursor;

    #[test]
    fn frame_lease_header_matches_frame_encode_for_all_kinds() {
        let mut state = ConnectionState::default();
        state.subscribe("s", Cursor(0)).unwrap();
        for kind in [
            FrameKind::Hello,
            FrameKind::Window,
            FrameKind::Delta,
            FrameKind::Page,
            FrameKind::Blob,
            FrameKind::Ack,
            FrameKind::Dropped,
            FrameKind::Error,
            FrameKind::Request,
            FrameKind::Unknown(42),
        ] {
            let frame = Frame::new(kind, b"{\"ok\":true}".to_vec()).unwrap();
            let expected = frame.encode();
            state.offer_reply(frame).unwrap();
            let lease = state.take().unwrap();
            assert_eq!(lease.raw(), expected);
            state.written(&lease);
        }
    }

    #[test]
    fn single_pass_parse_rejects_oversized_identifiers_on_large_payloads() {
        let long = "x".repeat(257);
        let payload = serde_json::json!({
            "method": "credit",
            "params": {"sid": long, "consumed": 1}
        });
        let frame = Frame::json(FrameKind::Request, &payload).unwrap();
        let pending = PendingFrame::parse(frame);
        assert!(matches!(pending.parsed, Some(Err(ConnError::IdentifierTooLong))));
    }
}
