use std::fmt;

use serde::de::{self, Deserialize, Deserializer, IgnoredAny, MapAccess, SeqAccess, Visitor};

use super::parse_common::{BorrowedKey, OptU64};
use super::*;

#[derive(Clone, Copy, Default)]
pub(super) enum CarrierValue {
    #[default]
    Missing,
    Null,
    DirectOnly,
    On,
    Other,
}

impl<'de> Deserialize<'de> for CarrierValue {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = CarrierValue;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("any JSON value")
            }
            fn visit_str<E: de::Error>(self, s: &str) -> Result<CarrierValue, E> {
                Ok(match s {
                    "direct-only" | "direct_only" => CarrierValue::DirectOnly,
                    "on" => CarrierValue::On,
                    _ => CarrierValue::Other,
                })
            }
            fn visit_unit<E: de::Error>(self) -> Result<CarrierValue, E> {
                Ok(CarrierValue::Null)
            }
            fn visit_none<E: de::Error>(self) -> Result<CarrierValue, E> {
                Ok(CarrierValue::Null)
            }
            fn visit_bool<E: de::Error>(self, _: bool) -> Result<CarrierValue, E> {
                Ok(CarrierValue::Other)
            }
            fn visit_i64<E: de::Error>(self, _: i64) -> Result<CarrierValue, E> {
                Ok(CarrierValue::Other)
            }
            fn visit_u64<E: de::Error>(self, _: u64) -> Result<CarrierValue, E> {
                Ok(CarrierValue::Other)
            }
            fn visit_f64<E: de::Error>(self, _: f64) -> Result<CarrierValue, E> {
                Ok(CarrierValue::Other)
            }
            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<CarrierValue, A::Error> {
                while seq.next_element::<IgnoredAny>()?.is_some() {}
                Ok(CarrierValue::Other)
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<CarrierValue, A::Error> {
                while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
                Ok(CarrierValue::Other)
            }
        }
        deserializer.deserialize_any(V)
    }
}

#[derive(Default)]
pub(super) struct TransportSection {
    pub(super) carrier: CarrierValue,
}

impl<'de> Deserialize<'de> for TransportSection {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = TransportSection;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("transport object")
            }
            ignore_non_map!();
            fn visit_map<A: MapAccess<'de>>(
                self,
                mut map: A,
            ) -> Result<TransportSection, A::Error> {
                let mut out = TransportSection::default();
                while let Some(key) = map.next_key::<BorrowedKey<'de>>()? {
                    if key.0.as_ref() == "tailnetCarrier" {
                        out.carrier = map.next_value()?;
                    } else {
                        let _ = map.next_value::<IgnoredAny>()?;
                    }
                }
                Ok(out)
            }
        }
        deserializer.deserialize_any(V)
    }
}

#[derive(Default)]
pub(super) struct TailnetCarrierDoc {
    pub(super) nested: CarrierValue,
    pub(super) flat: CarrierValue,
}

impl<'de> Deserialize<'de> for TailnetCarrierDoc {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = TailnetCarrierDoc;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("settings object")
            }
            ignore_non_map!();
            fn visit_map<A: MapAccess<'de>>(
                self,
                mut map: A,
            ) -> Result<TailnetCarrierDoc, A::Error> {
                let mut out = TailnetCarrierDoc::default();
                while let Some(key) = map.next_key::<BorrowedKey<'de>>()? {
                    match key.0.as_ref() {
                        "transport" => out.nested = map.next_value::<TransportSection>()?.carrier,
                        "transport.tailnetCarrier" => out.flat = map.next_value()?,
                        _ => {
                            let _ = map.next_value::<IgnoredAny>()?;
                        }
                    }
                }
                Ok(out)
            }
        }
        deserializer.deserialize_any(V)
    }
}

#[derive(Clone, Copy, Default)]
pub(super) enum UltraField {
    #[default]
    Other,
    Off,
    Auto,
    Always,
}

impl<'de> Deserialize<'de> for UltraField {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = UltraField;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("any JSON value")
            }
            fn visit_str<E: de::Error>(self, s: &str) -> Result<UltraField, E> {
                Ok(match s {
                    "off" => UltraField::Off,
                    "always" => UltraField::Always,
                    "auto" => UltraField::Auto,
                    _ => UltraField::Other,
                })
            }
            fn visit_bool<E: de::Error>(self, _: bool) -> Result<UltraField, E> {
                Ok(UltraField::Other)
            }
            fn visit_i64<E: de::Error>(self, _: i64) -> Result<UltraField, E> {
                Ok(UltraField::Other)
            }
            fn visit_u64<E: de::Error>(self, _: u64) -> Result<UltraField, E> {
                Ok(UltraField::Other)
            }
            fn visit_f64<E: de::Error>(self, _: f64) -> Result<UltraField, E> {
                Ok(UltraField::Other)
            }
            fn visit_unit<E: de::Error>(self) -> Result<UltraField, E> {
                Ok(UltraField::Other)
            }
            fn visit_none<E: de::Error>(self) -> Result<UltraField, E> {
                Ok(UltraField::Other)
            }
            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<UltraField, A::Error> {
                while seq.next_element::<IgnoredAny>()?.is_some() {}
                Ok(UltraField::Other)
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<UltraField, A::Error> {
                while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
                Ok(UltraField::Other)
            }
        }
        deserializer.deserialize_any(V)
    }
}

#[derive(Default)]
pub(super) struct RemoteUltraSection {
    pub(super) ultra: UltraField,
    pub(super) ultra_mode: OptBool,
}

impl<'de> Deserialize<'de> for RemoteUltraSection {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = RemoteUltraSection;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("remote object")
            }
            ignore_non_map!();
            fn visit_map<A: MapAccess<'de>>(
                self,
                mut map: A,
            ) -> Result<RemoteUltraSection, A::Error> {
                let mut out = RemoteUltraSection::default();
                while let Some(key) = map.next_key::<BorrowedKey<'de>>()? {
                    match key.0.as_ref() {
                        "ultra" => out.ultra = map.next_value()?,
                        "ultraMode" => out.ultra_mode = map.next_value()?,
                        _ => {
                            let _ = map.next_value::<IgnoredAny>()?;
                        }
                    }
                }
                Ok(out)
            }
        }
        deserializer.deserialize_any(V)
    }
}

#[derive(Default)]
pub(super) struct UltraDoc {
    pub(super) remote: RemoteUltraSection,
}

impl<'de> Deserialize<'de> for UltraDoc {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = UltraDoc;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("settings object")
            }
            ignore_non_map!();
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<UltraDoc, A::Error> {
                let mut out = UltraDoc::default();
                while let Some(key) = map.next_key::<BorrowedKey<'de>>()? {
                    if key.0.as_ref() == "remote" {
                        out.remote = map.next_value()?;
                    } else {
                        let _ = map.next_value::<IgnoredAny>()?;
                    }
                }
                Ok(out)
            }
        }
        deserializer.deserialize_any(V)
    }
}

#[derive(Default)]
pub(super) struct RemoteShareIdleSection {
    pub(super) minutes: Option<u64>,
}

impl<'de> Deserialize<'de> for RemoteShareIdleSection {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = RemoteShareIdleSection;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("remote object")
            }
            ignore_non_map!();
            fn visit_map<A: MapAccess<'de>>(
                self,
                mut map: A,
            ) -> Result<RemoteShareIdleSection, A::Error> {
                let mut out = RemoteShareIdleSection::default();
                while let Some(key) = map.next_key::<BorrowedKey<'de>>()? {
                    if key.0.as_ref() == "agentShareIdleMinutes" {
                        out.minutes = map.next_value::<OptU64>()?.0;
                    } else {
                        let _ = map.next_value::<IgnoredAny>()?;
                    }
                }
                Ok(out)
            }
        }
        deserializer.deserialize_any(V)
    }
}

#[derive(Default)]
pub(super) struct ShareIdleDoc {
    pub(super) minutes: Option<u64>,
}

impl<'de> Deserialize<'de> for ShareIdleDoc {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = ShareIdleDoc;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("settings object")
            }
            ignore_non_map!();
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<ShareIdleDoc, A::Error> {
                let mut out = ShareIdleDoc::default();
                while let Some(key) = map.next_key::<BorrowedKey<'de>>()? {
                    if key.0.as_ref() == "remote" {
                        out.minutes = map.next_value::<RemoteShareIdleSection>()?.minutes;
                    } else {
                        let _ = map.next_value::<IgnoredAny>()?;
                    }
                }
                Ok(out)
            }
        }
        deserializer.deserialize_any(V)
    }
}
