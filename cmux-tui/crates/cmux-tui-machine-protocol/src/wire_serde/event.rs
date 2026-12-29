use std::fmt;

use serde::de::{self, Deserializer, Error as _, IgnoredAny, MapAccess, Visitor};
use serde::ser::SerializeMap as _;
use serde::{Deserialize, Serialize, Serializer};

use super::buffered::BufferedValue;
use crate::{
    ConnectionClosedEvent, ConnectionProgressEvent, EventEnvelope, LaneVmMoveProgressEvent,
    NoticeDelivery, Protocol, ProviderEvent, ProviderNotice, SnapshotChangedEvent, Version,
};

#[derive(Clone, Copy, PartialEq, Eq)]
enum EventTag {
    SnapshotChanged,
    ConnectionClosed,
    ConnectionProgress,
    Notice,
    LaneVmMoveProgress,
    Unknown,
}

impl EventTag {
    fn from_str(value: &str) -> Self {
        match value {
            "snapshot_changed" => Self::SnapshotChanged,
            "connection_closed" => Self::ConnectionClosed,
            "connection_progress" => Self::ConnectionProgress,
            "notice" => Self::Notice,
            "lane_vm_move_progress" => Self::LaneVmMoveProgress,
            _ => Self::Unknown,
        }
    }

    const fn name(self) -> &'static str {
        match self {
            Self::SnapshotChanged => "snapshot_changed",
            Self::ConnectionClosed => "connection_closed",
            Self::ConnectionProgress => "connection_progress",
            Self::Notice => "notice",
            Self::LaneVmMoveProgress => "lane_vm_move_progress",
            Self::Unknown => "unknown",
        }
    }
}

impl<'de> Deserialize<'de> for EventTag {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct EventTagVisitor;
        impl Visitor<'_> for EventTagVisitor {
            type Value = EventTag;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("provider event name string")
            }
            fn visit_str<E: de::Error>(self, value: &str) -> Result<Self::Value, E> {
                Ok(EventTag::from_str(value))
            }
        }
        deserializer.deserialize_str(EventTagVisitor)
    }
}

fn serialize_event_entries<M: serde::ser::SerializeMap>(
    map: &mut M,
    event: &ProviderEvent,
) -> Result<(), M::Error> {
    match event {
        ProviderEvent::SnapshotChanged(p) => {
            map.serialize_entry("event", "snapshot_changed")?;
            map.serialize_entry("params", p)
        }
        ProviderEvent::ConnectionClosed(p) => {
            map.serialize_entry("event", "connection_closed")?;
            map.serialize_entry("params", p)
        }
        ProviderEvent::ConnectionProgress(p) => {
            map.serialize_entry("event", "connection_progress")?;
            map.serialize_entry("params", p)
        }
        ProviderEvent::Notice(p) => {
            map.serialize_entry("event", "notice")?;
            map.serialize_entry("params", p)
        }
        ProviderEvent::LaneVmMoveProgress(p) => {
            map.serialize_entry("event", "lane_vm_move_progress")?;
            map.serialize_entry("params", p)
        }
        ProviderEvent::Unknown => map.serialize_entry("event", "unknown"),
    }
}

fn decode_event_params_from_map<'de, A: MapAccess<'de>>(
    tag: EventTag,
    map: &mut A,
) -> Result<ProviderEvent, A::Error> {
    let invalid = |_| A::Error::custom(format!("invalid params for provider event `{}`", tag.name()));
    Ok(match tag {
        EventTag::SnapshotChanged => {
            ProviderEvent::SnapshotChanged(map.next_value::<SnapshotChangedEvent>().map_err(invalid)?)
        }
        EventTag::ConnectionClosed => ProviderEvent::ConnectionClosed(
            map.next_value::<ConnectionClosedEvent>().map_err(invalid)?,
        ),
        EventTag::ConnectionProgress => ProviderEvent::ConnectionProgress(
            map.next_value::<ConnectionProgressEvent>().map_err(invalid)?,
        ),
        EventTag::Notice => {
            ProviderEvent::Notice(map.next_value::<ProviderNotice>().map_err(invalid)?)
        }
        EventTag::LaneVmMoveProgress => ProviderEvent::LaneVmMoveProgress(
            map.next_value::<LaneVmMoveProgressEvent>().map_err(invalid)?,
        ),
        EventTag::Unknown => {
            let _: IgnoredAny = map.next_value()?;
            ProviderEvent::Unknown
        }
    })
}

fn decode_event_params_buffered<E: de::Error>(
    tag: EventTag,
    params: BufferedValue,
) -> Result<ProviderEvent, E> {
    let invalid = |_| E::custom(format!("invalid params for provider event `{}`", tag.name()));
    Ok(match tag {
        EventTag::SnapshotChanged => ProviderEvent::SnapshotChanged(
            SnapshotChangedEvent::deserialize(params).map_err(invalid)?,
        ),
        EventTag::ConnectionClosed => ProviderEvent::ConnectionClosed(
            ConnectionClosedEvent::deserialize(params).map_err(invalid)?,
        ),
        EventTag::ConnectionProgress => ProviderEvent::ConnectionProgress(
            ConnectionProgressEvent::deserialize(params).map_err(invalid)?,
        ),
        EventTag::Notice => {
            ProviderEvent::Notice(ProviderNotice::deserialize(params).map_err(invalid)?)
        }
        EventTag::LaneVmMoveProgress => ProviderEvent::LaneVmMoveProgress(
            LaneVmMoveProgressEvent::deserialize(params).map_err(invalid)?,
        ),
        EventTag::Unknown => ProviderEvent::Unknown,
    })
}

/// `{"event": NAME, "params": ...}`; a NAME this build doesn't know reads as [`ProviderEvent::Unknown`]
/// whatever its params (`#[serde(other)]` takes only a variant with no content).
impl<'de> Deserialize<'de> for ProviderEvent {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        enum EventField {
            Event,
            Params,
            Ignore,
        }

        impl<'de> Deserialize<'de> for EventField {
            fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
                struct FieldVisitor;
                impl Visitor<'_> for FieldVisitor {
                    type Value = EventField;
                    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                        f.write_str("provider event field name")
                    }
                    fn visit_str<E: de::Error>(self, value: &str) -> Result<Self::Value, E> {
                        Ok(match value {
                            "event" => EventField::Event,
                            "params" => EventField::Params,
                            _ => EventField::Ignore,
                        })
                    }
                }
                deserializer.deserialize_identifier(FieldVisitor)
            }
        }

        struct EventVisitor;

        impl<'de> Visitor<'de> for EventVisitor {
            type Value = ProviderEvent;

            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("provider event map")
            }

            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut tag: Option<EventTag> = None;
                let mut event: Option<ProviderEvent> = None;
                let mut buffered_params: Option<BufferedValue> = None;

                while let Some(field) = map.next_key::<EventField>()? {
                    match field {
                        EventField::Event => {
                            if tag.is_some() {
                                return Err(A::Error::duplicate_field("event"));
                            }
                            tag = Some(map.next_value()?);
                        }
                        EventField::Params => {
                            if event.is_some() || buffered_params.is_some() {
                                return Err(A::Error::duplicate_field("params"));
                            }
                            if let Some(t) = tag {
                                event = Some(decode_event_params_from_map(t, &mut map)?);
                            } else {
                                buffered_params = Some(map.next_value()?);
                            }
                        }
                        EventField::Ignore => {
                            let _: IgnoredAny = map.next_value()?;
                        }
                    }
                }

                let tag = tag.ok_or_else(|| A::Error::missing_field("event"))?;
                if tag == EventTag::Unknown {
                    return Ok(ProviderEvent::Unknown);
                }
                match (event, buffered_params) {
                    (Some(ev), _) => Ok(ev),
                    (None, Some(raw)) => decode_event_params_buffered(tag, raw),
                    // A known name whose params don't read is a broken frame, not a newer event.
                    (None, None) => Err(A::Error::custom(format!(
                        "invalid params for provider event `{}`",
                        tag.name()
                    ))),
                }
            }
        }

        deserializer.deserialize_map(EventVisitor)
    }
}

impl Serialize for EventEnvelope {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let len = 3usize
            .saturating_add(usize::from(self.delivery.is_some()))
            .saturating_add(usize::from(!matches!(self.event, ProviderEvent::Unknown)));
        let mut map = serializer.serialize_map(Some(len))?;
        map.serialize_entry("protocol", &self.protocol)?;
        map.serialize_entry("version", &self.version)?;
        if let Some(delivery) = &self.delivery {
            map.serialize_entry("delivery", delivery)?;
        }
        serialize_event_entries(&mut map, &self.event)?;
        map.end()
    }
}

enum EventEnvField {
    Protocol,
    Version,
    Delivery,
    Event,
    Params,
    Ignore,
}

impl<'de> Deserialize<'de> for EventEnvField {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct FieldVisitor;
        impl Visitor<'_> for FieldVisitor {
            type Value = EventEnvField;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("event envelope field name")
            }
            fn visit_str<E: de::Error>(self, value: &str) -> Result<Self::Value, E> {
                Ok(match value {
                    "protocol" => EventEnvField::Protocol,
                    "version" => EventEnvField::Version,
                    "delivery" => EventEnvField::Delivery,
                    "event" => EventEnvField::Event,
                    "params" => EventEnvField::Params,
                    _ => EventEnvField::Ignore,
                })
            }
        }
        deserializer.deserialize_identifier(FieldVisitor)
    }
}

impl<'de> Deserialize<'de> for EventEnvelope {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct EnvelopeVisitor;

        impl<'de> Visitor<'de> for EnvelopeVisitor {
            type Value = EventEnvelope;

            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("event envelope map")
            }

            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut protocol: Option<Protocol> = None;
                let mut version: Option<Version> = None;
                let mut delivery: Option<Option<NoticeDelivery>> = None;
                let mut tag: Option<EventTag> = None;
                let mut event: Option<ProviderEvent> = None;
                let mut buffered_params: Option<BufferedValue> = None;

                while let Some(field) = map.next_key::<EventEnvField>()? {
                    match field {
                        EventEnvField::Protocol => {
                            if protocol.is_some() {
                                return Err(A::Error::duplicate_field("protocol"));
                            }
                            protocol = Some(map.next_value()?);
                        }
                        EventEnvField::Version => {
                            if version.is_some() {
                                return Err(A::Error::duplicate_field("version"));
                            }
                            version = Some(map.next_value()?);
                        }
                        EventEnvField::Delivery => {
                            if delivery.is_some() {
                                return Err(A::Error::duplicate_field("delivery"));
                            }
                            delivery = Some(map.next_value()?);
                        }
                        EventEnvField::Event => {
                            if tag.is_some() {
                                return Err(A::Error::duplicate_field("event"));
                            }
                            tag = Some(map.next_value()?);
                        }
                        EventEnvField::Params => {
                            if event.is_some() || buffered_params.is_some() {
                                return Err(A::Error::duplicate_field("params"));
                            }
                            if let Some(t) = tag {
                                event = Some(decode_event_params_from_map(t, &mut map)?);
                            } else {
                                buffered_params = Some(map.next_value()?);
                            }
                        }
                        EventEnvField::Ignore => {
                            let _: IgnoredAny = map.next_value()?;
                        }
                    }
                }

                let protocol = protocol.ok_or_else(|| A::Error::missing_field("protocol"))?;
                let version = version.ok_or_else(|| A::Error::missing_field("version"))?;
                let tag = tag.ok_or_else(|| A::Error::missing_field("event"))?;
                let event = if tag == EventTag::Unknown {
                    ProviderEvent::Unknown
                } else {
                    match (event, buffered_params) {
                        (Some(ev), _) => ev,
                        (None, Some(raw)) => decode_event_params_buffered(tag, raw)?,
                        (None, None) => {
                            return Err(A::Error::custom(format!(
                                "invalid params for provider event `{}`",
                                tag.name()
                            )));
                        }
                    }
                };
                Ok(EventEnvelope {
                    protocol,
                    version,
                    delivery: delivery.flatten(),
                    event,
                })
            }
        }

        deserializer.deserialize_map(EnvelopeVisitor)
    }
}

