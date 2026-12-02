use std::collections::BTreeSet;
use std::path::{Path, PathBuf};

use cmux_mobile_host::paint_latency::Report;
use cmux_mobile_host::phone_frames::Pan;
use cmux_mobile_host::services::{LINK_PROTOCOL, version_reply};
use cmux_mobile_link::frame::FrameType;
use cmux_mobile_link::key_echo;
use cmux_mobile_link::link::{self, CloseInfo, OpenRequest};
use cmux_mobile_link::link_stat::{self, LinkStat, Reason, RttSummary};
use cmux_mobile_link::names::{self, HostService};
use cmux_mobile_link::outbox_wait::OutboxWaitSummary;
use cmux_mobile_link::{build_space, dial, signaling};
use cmux_wire_lockstep::{Manifest, OldPeer, assert_manifest_current, base_manifest};
use serde::Serialize;
use serde::de::{DeserializeOwned, Deserializer, Error, Visitor};
use serde_json::Value;

fn path() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../../cmux-tui/spec/wire/mobile-link.json")
}

pub(super) fn base() -> OldPeer {
    let snapshot = std::fs::read_to_string(path()).expect("committed mobile-link manifest");
    OldPeer::new(base_manifest("mobile-link", &snapshot).unwrap())
}

fn fields(set: &mut BTreeSet<String>, message: &str, value: impl Serialize) {
    let value = serde_json::to_value(value).unwrap();
    for key in value.as_object().unwrap().keys().filter(|key| key.as_str() != "type") {
        set.insert(format!("field:{message}#{key}"));
    }
}

// A derive(Deserialize) struct supplies all accepted field names to its deserializer,
// including optional fields absent from an ordinary example on the wire.
struct StructFields<'a>(&'a mut &'static [&'static str]);

impl<'de> Deserializer<'de> for StructFields<'_> {
    type Error = serde::de::value::Error;

    fn deserialize_struct<V: Visitor<'de>>(
        self,
        _: &'static str,
        fields: &'static [&'static str],
        _: V,
    ) -> Result<V::Value, Self::Error> {
        *self.0 = fields;
        Err(Self::Error::custom("collected fields"))
    }

    fn deserialize_any<V: Visitor<'de>>(self, _: V) -> Result<V::Value, Self::Error> {
        Err(Self::Error::custom("expected a struct"))
    }

    serde::forward_to_deserialize_any! {
        bool i8 i16 i32 i64 i128 u8 u16 u32 u64 u128 f32 f64 char str string bytes byte_buf
        option unit unit_struct newtype_struct seq tuple tuple_struct map enum identifier ignored_any
    }
}

fn schema_fields<T: DeserializeOwned>(set: &mut BTreeSet<String>, context: &str) {
    let mut keys = &[][..];
    let _ = T::deserialize(StructFields(&mut keys));
    assert!(!keys.is_empty(), "{} must have named fields", std::any::type_name::<T>());
    set.extend(keys.iter().map(|key| format!("field:{context}#{key}")));
}

pub(super) fn manifest() -> Manifest {
    let mut manifest = Manifest::new(
        "mobile-link",
        "hostd version.capabilities; daemon identify/set-client-info; signaling offer/answer lanes and WireGuard version",
    );
    for cap in names::ALL {
        for name in cap.wire_names {
            if let Some(service) = name.strip_prefix("service:") {
                assert!(
                    HostService::parse(service).is_some(),
                    "{} gates unknown host service {service}",
                    cap.name
                );
            }
        }
        let names = cap.wire_names.iter().map(|name| (*name).to_owned()).collect();
        assert!(manifest.capabilities.insert(cap.name.to_owned(), names).is_none());
    }
    manifest.capabilities.insert(
        dial::tailnet::CAPABILITY.to_owned(),
        dial::tailnet::WIRE_NAMES.iter().map(|name| (*name).to_owned()).collect(),
    );
    manifest
        .capabilities
        .insert(dial::WEBRTC_MEDIA_LANE.to_owned(), ["field:webrtc-offer#mediaFor".to_owned()].into());
    manifest.capabilities.insert(
        link::LIVENESS_LANE.to_owned(),
        [
            format!("control:liveness/ping={}", link::DATAGRAM_PING),
            format!("control:liveness/pong={}", link::DATAGRAM_PONG),
        ]
        .into(),
    );
    // A channel's messages also travel as class datagrams only between peers that both list it.
    manifest.capabilities.insert(
        cmux_mobile_link::classes::CLASSES_LANE.to_owned(),
        [
            FrameType::Sequenced.wire_name().to_owned(),
            format!("control:liveness/class={}", cmux_mobile_link::classes::DATAGRAM_CLASS),
            format!("control:liveness/screen={}", cmux_mobile_link::classes::DATAGRAM_SCREEN),
        ]
        .into(),
    );
    // A screen channel's base-carrying kind-4 datagrams and their kind-5 acknowledgements go only to a
    // peer that also lists the screen lane; kind 4 itself is the classes lane's.
    manifest.capabilities.insert(
        cmux_mobile_link::classes::SCREEN_LANE.to_owned(),
        [format!("control:liveness/screen-ack={}", cmux_mobile_link::classes::DATAGRAM_SCREEN_ACK)].into(),
    );
    // The reliable link's frames go only to a peer that listed `reliable` in its first signal.
    manifest.capabilities.insert(
        cmux_mobile_link::RELIABLE_LANE.to_owned(),
        [FrameType::Seq, FrameType::Ack, FrameType::Hello, FrameType::Bye]
            .map(|frame| frame.wire_name().to_owned())
            .into(),
    );
    // Each tunnel feature is keyed by the version that brought it, never the current WG_VERSION: a
    // bump must add a capability, not rename an old one. Reach goes only to a version-2 peer or newer.
    // Peers send the endpoint announcements on every version.
    manifest.capabilities.insert(
        format!("wg-version={}", signaling::WG_REACH_VERSION),
        ["event:reach", "field:reach#t", "field:reach#from", "field:reach#via"].map(str::to_owned).into(),
    );
    // Version 3 (cell beside Wi-Fi, 2026-11-25 to 2026-12-01) is undone: a version-3 peer's
    // datagrams still decode, and its `metered` message is skipped as unreadable.
    manifest.retired.insert(
        "wg-version=3".into(),
        "cell beside Wi-Fi undone 2026-12-01; a version-3 peer's metered message is skipped".into(),
    );
    manifest.versions.insert("hostd-link".into(), LINK_PROTOCOL);
    manifest.versions.insert("link_stat".into(), link_stat::VERSION.into());
    manifest.versions.insert("wireguard".into(), signaling::WG_VERSION);
    manifest.accepts.insert("wireguard".into(), [0, signaling::WG_REACH_VERSION, 3].into());

    let mut vocabulary = super::signals::names();
    vocabulary.extend(super::worker::control_names());
    // These two controls were added after phone-frames-v1 without a new capability.
    use cmux_mobile_host::paint_latency::{Line, clock_answer, kind_of};
    let clock: Value = serde_json::from_slice(&clock_answer(1.0, 2.0)).unwrap();
    let paint = serde_json::json!({"kind":"paint","samples":[]});
    for line in [clock, paint] {
        let kind = line["kind"].as_str().unwrap();
        assert_eq!(
            kind,
            match kind_of(&serde_json::to_vec(&line).unwrap()).unwrap() {
                Line::Clock(_) => "clock",
                Line::Paint => "paint",
            }
        );
        vocabulary.insert(format!("control:phone-frames/{kind}"));
        fields(&mut vocabulary, &format!("phone-frames/{kind}"), &line);
    }
    schema_fields::<Report>(&mut vocabulary, "phone-frames/paint");
    // The pan schema is shared by both original phone-frames-v1 message kinds.
    let pans = manifest.capabilities.get_mut(names::PHONE_FRAMES).unwrap();
    for kind in ["tui", "scrollback"] {
        assert!(pans.contains(&format!("control:phone-frames/{kind}")));
        schema_fields::<Pan>(pans, &format!("phone-frames/{kind}"));
    }
    vocabulary.extend(FrameType::ALL.iter().map(|frame| frame.wire_name().to_owned()));
    vocabulary.extend(HostService::ALL.iter().map(|service| format!("service:{}", service.as_str())));
    // The phone creates the input data channel before the answer lists supported lanes.
    for label in [dial::webrtc::LABEL, dial::webrtc::INPUT_LABEL] {
        vocabulary.insert(format!("control:data-channel/{label}"));
    }
    // The auth channel uses untagged JSON objects. Open parameters and data fields
    // have different contracts even when a key appears in both.
    vocabulary.extend(
        [
            "kind",
            "identityKey",
            "approvalKey",
            "action",
            "name",
            "bundleId",
            "appBuild",
            "macNonce",
            "pushKey",
            "pushKeySignature",
        ]
        .map(|key| format!("param:auth#{key}")),
    );
    vocabulary.extend(
        [
            "challenge",
            "mac",
            "macKey",
            "macSignature",
            "macBoxKey",
            "macBoxSignature",
            "signature",
            "ok",
            "pending",
        ]
        .map(|key| format!("field:auth#{key}")),
    );
    vocabulary.extend(["pair", "unpair"].map(|action| format!("control:auth/{action}")));
    // Worker presence carries additional optional properties beyond Rust's MacPresence projection.
    vocabulary.extend(["machineId", "quietMs", "removed"].map(|key| format!("field:mac#{key}")));
    schema_fields::<OpenRequest>(&mut vocabulary, "open");
    schema_fields::<CloseInfo>(&mut vocabulary, "close");
    fields(&mut vocabulary, "version", version_reply(&super::host_service::config()));

    // CloseInfo also carries application-defined reasons. These are the protocol-owned codes.
    for code in [
        "asleep",
        "bad_channel",
        "bad_request",
        "busy",
        "cancelled",
        "closed",
        "denied",
        "dropped",
        "ended",
        "eof",
        "evicted",
        "fingerprint_mismatch",
        "forbidden",
        "io",
        "link_closed",
        "link_failed",
        "no_browser_host",
        "no_surface_host",
        "no_waiting_request",
        "not_found",
        "not_offered",
        "overflow",
        "phone_closed",
        "protocol",
        "rate_limited",
        "refused",
        "replaced",
        "revoked",
        "stale",
        "stalled",
        "timeout",
        "too_large",
        "unavailable",
        "unknown_service",
        "unpaired",
    ] {
        vocabulary.insert(format!("control:close/{code}"));
    }
    vocabulary.extend(
        [signaling::APP_PING, signaling::APP_PONG].map(|word| format!("control:signaling-text/{word}")),
    );
    vocabulary.extend(["ping", "pong"].map(|word| format!("control:websocket/{word}")));
    vocabulary.insert(format!("header:{}", build_space::HEADER));
    vocabulary.insert("header:authorization".into());
    let stat = LinkStat {
        kind: "link_stat",
        v: link_stat::VERSION,
        transport: "webrtc",
        path: "direct",
        reason: Reason::First,
        setup_ms: Some(0),
        marks: link_stat::MARKS.iter().map(|&mark| (mark, 0)).collect(),
        rtt: RttSummary::of(&[1]),
        pings: 1,
        lost: 0,
        switches: 0,
        net: "other",
        up_s: 0,
        end: Some("app"),
        lib: "test",
        egress: Some("proxy"),
        // Every optional field set, so each one's wire name is in the manifest.
        echo: key_echo::Summary::of(&[1]),
        ack: key_echo::Summary::of(&[1]),
        spike_count: 1,
        spikes: vec![[0, 1, 1]],
        outbox_us: Some(OutboxWaitSummary { n: 1, p50: 1, p95: 1, p99: 1, max: 1 }),
    };
    vocabulary.insert(format!("event:{}", stat.kind));
    fields(&mut vocabulary, stat.kind, &stat);
    fields(&mut vocabulary, "link_stat.rtt", stat.rtt.unwrap());
    fields(&mut vocabulary, "link_stat.marks", &stat.marks);
    fields(&mut vocabulary, "link_stat.echo", stat.echo.unwrap());
    fields(&mut vocabulary, "link_stat.ack", stat.ack.unwrap());
    fields(&mut vocabulary, "link_stat.outboxUs", stat.outbox_us.unwrap());
    let gated = manifest.names();
    manifest.legacy = vocabulary.into_iter().filter(|name| !gated.contains(name.as_str())).collect();
    // NAT port mapping (2026-11-25 to 2026-12-01) is undone: a Mac that still labels an endpoint
    // `mapped` is read as offering a plain endpoint, and its link_stat `portmap` is not sent.
    for name in [
        "field:endpoints#mapped",
        "field:endpoints#mappedBy",
        "field:wg-endpoints#mapped",
        "field:wg-endpoints#mappedBy",
        "field:link_stat#portmap",
        "field:link_stat.portmap#by",
        "field:link_stat.portmap#used",
    ] {
        manifest.retired.insert(
            name.into(),
            "NAT port mapping undone 2026-12-01; the mapped endpoint reads as a plain one".into(),
        );
    }
    // The nearby-Mac local hub (2026-11-24 to 2026-12-01) is undone: no hub sends `hubVersion`, and
    // the Worker never did.
    manifest.retired.insert(
        "field:hello#hubVersion".into(),
        "local hub undone 2026-12-01; a hello's hubVersion is ignored".into(),
    );
    // The parked link (2026-11-23 to 2026-12-01) is undone on both ends: this phone never parks,
    // and this Mac answers an older phone's `_link.park` with `unknown_service`, which that phone
    // reads as a Mac that predates parking (it keeps its keepalive). No park, so no deflated data.
    manifest.retired.insert(
        "deflate-v1".into(),
        "parked link undone 2026-12-01; frame 5 is never sent and stays unused".into(),
    );
    for name in [
        "service:_link.park",
        "param:_link.park#hold_ms",
        "param:_link.park#encoding",
        "control:close/parked",
    ] {
        manifest.retired.insert(
            name.into(),
            "parked link undone 2026-12-01; a park is refused as unknown_service".into(),
        );
    }
    // The peer relay offered over hub presence (#69256, #69450; flagged off) is undone: no Mac
    // lists `peer-relay-v1`, so no phone asks for one, and a wg-relay's `peerRelay` is ignored.
    for name in ["peer-relay-v1", "field:wg-relay#peerRelay"] {
        manifest.retired.insert(
            name.into(),
            "peer relay undone 2026-12-01; no Mac lists it, a wg-relay's peerRelay is ignored".into(),
        );
    }
    // The early relay ticket (#56608) is undone: the hub no longer answers `ticketEarly` with
    // `wg-ticket`, so a phone that asks reads it as an older hub and takes wg-resp's ticket.
    for name in ["event:wg-ticket", "field:wg-init#ticketEarly"] {
        manifest.retired.insert(
            name.into(),
            "early relay ticket undone 2026-12-01; the ticket comes with wg-resp, as from an older hub"
                .into(),
        );
    }
    // The hop/1 PoP beside TURN (#54390) is undone: no endpoint or link_stat names a hop, and an
    // old peer's `hop` fields are ignored (its plain WireGuard and TURN paths stay).
    for name in ["field:endpoints#hop", "field:wg-endpoints#hop", "field:wg-init#hop", "field:link_stat#hop"]
    {
        manifest.retired.insert(
            name.into(),
            "hop PoP undone 2026-12-01; an old peer's hop fields are ignored, TURN stays".into(),
        );
    }
    // The class 3 background tier (#65944) is undone: an open no longer says `background`; a
    // Mac that reads it runs the open in the normal class.
    manifest.retired.insert(
        "field:open#background".into(),
        "background tier undone 2026-12-01; every open runs in the normal class".into(),
    );
    // The direct LAN path (#55792) is undone: no Mac lists `lan-direct-v1`, and an older phone
    // that opens `lan` anyway is refused `unknown_service` and keeps its other paths.
    manifest.retired.insert(
        "service:lan".into(),
        "direct LAN path undone 2026-12-01; an open is refused as unknown_service".into(),
    );
    // The hub's 90 s silent-Mac close (#55281) is undone, so the hub never closes with 4005;
    // hostd still reconnects on a 4005 from a hub that runs it (#68835).
    manifest.retired.insert(
        "control:ws-close#4005".into(),
        "silent-Mac reaper undone 2026-12-01; hostd still reconnects on a 4005 (#68835)".into(),
    );
    // Answering a pairing request from another paired device (2026-11-22 to 2026-12-01) is
    // undone: this Mac no longer lists `pair-requests-v1`, and an older peer that opens the
    // service anyway is refused `unknown_service`.
    manifest.retired.insert(
        "pair-requests-v1".into(),
        "pair-requests undone 2026-12-01; the Mac does not list it, an open is refused".into(),
    );
    for name in [
        "service:pair-requests",
        "control:pair-requests/list",
        "control:pair-requests/answer",
        "param:pair-requests#action",
        "param:pair-requests#deviceId",
        "param:pair-requests#fingerprint",
        "param:pair-requests#allow",
    ] {
        manifest.retired.insert(
            name.into(),
            "pair-requests undone 2026-12-01; an open is refused as unknown_service".into(),
        );
    }
    manifest
}

#[test]
fn mobile_link_manifest_is_current() {
    assert_manifest_current(&manifest(), &path()).unwrap();
}
