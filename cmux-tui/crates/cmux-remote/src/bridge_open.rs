use std::fmt;

use cmux_remote_protocol::{
    MUX_INPUT_V1_FEATURE, MUX_LINE_ZLIB_V1_FEATURE, Service, ServiceControl,
};

use super::{BridgeError, ServiceOpenFeatures};

#[derive(serde::Deserialize)]
struct OpenedMarker<'a> {
    #[serde(rename = "type", borrow)]
    kind: Option<std::borrow::Cow<'a, str>>,
}

#[derive(serde::Deserialize)]
struct OpenedFeatures {
    #[serde(default, deserialize_with = "deserialize_opened_feature_flags")]
    features: ServiceOpenFeatures,
}

enum OpenedFeatureItem {
    MuxInputV1,
    MuxLineZlibV1,
    Other,
}

impl<'de> serde::Deserialize<'de> for OpenedFeatureItem {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where
        D: serde::Deserializer<'de>,
    {
        struct Visitor;

        impl<'de> serde::de::Visitor<'de> for Visitor {
            type Value = OpenedFeatureItem;

            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("any JSON value")
            }

            fn visit_str<E>(self, v: &str) -> Result<Self::Value, E> {
                if v == MUX_INPUT_V1_FEATURE {
                    Ok(OpenedFeatureItem::MuxInputV1)
                } else if v == MUX_LINE_ZLIB_V1_FEATURE {
                    Ok(OpenedFeatureItem::MuxLineZlibV1)
                } else {
                    Ok(OpenedFeatureItem::Other)
                }
            }

            fn visit_bool<E>(self, _: bool) -> Result<Self::Value, E> {
                Ok(OpenedFeatureItem::Other)
            }
            fn visit_i64<E>(self, _: i64) -> Result<Self::Value, E> {
                Ok(OpenedFeatureItem::Other)
            }
            fn visit_u64<E>(self, _: u64) -> Result<Self::Value, E> {
                Ok(OpenedFeatureItem::Other)
            }
            fn visit_f64<E>(self, _: f64) -> Result<Self::Value, E> {
                Ok(OpenedFeatureItem::Other)
            }
            fn visit_unit<E>(self) -> Result<Self::Value, E> {
                Ok(OpenedFeatureItem::Other)
            }
            fn visit_none<E>(self) -> Result<Self::Value, E> {
                Ok(OpenedFeatureItem::Other)
            }

            fn visit_seq<A>(self, mut seq: A) -> Result<Self::Value, A::Error>
            where
                A: serde::de::SeqAccess<'de>,
            {
                while seq.next_element::<serde::de::IgnoredAny>()?.is_some() {}
                Ok(OpenedFeatureItem::Other)
            }

            fn visit_map<A>(self, mut map: A) -> Result<Self::Value, A::Error>
            where
                A: serde::de::MapAccess<'de>,
            {
                while map.next_entry::<serde::de::IgnoredAny, serde::de::IgnoredAny>()?.is_some() {}
                Ok(OpenedFeatureItem::Other)
            }
        }

        deserializer.deserialize_any(Visitor)
    }
}

fn deserialize_opened_feature_flags<'de, D>(
    deserializer: D,
) -> Result<ServiceOpenFeatures, D::Error>
where
    D: serde::Deserializer<'de>,
{
    struct Visitor;

    impl<'de> serde::de::Visitor<'de> for Visitor {
        type Value = ServiceOpenFeatures;

        fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
            f.write_str("optional features array")
        }

        fn visit_seq<A>(self, mut seq: A) -> Result<Self::Value, A::Error>
        where
            A: serde::de::SeqAccess<'de>,
        {
            let mut flags = ServiceOpenFeatures::default();
            while let Some(item) = seq.next_element::<OpenedFeatureItem>()? {
                match item {
                    OpenedFeatureItem::MuxInputV1 => flags.mux_input_v1 = true,
                    OpenedFeatureItem::MuxLineZlibV1 => flags.mux_line_zlib_v1 = true,
                    OpenedFeatureItem::Other => {}
                }
            }
            Ok(flags)
        }

        fn visit_bool<E>(self, _: bool) -> Result<Self::Value, E> {
            Ok(ServiceOpenFeatures::default())
        }
        fn visit_i64<E>(self, _: i64) -> Result<Self::Value, E> {
            Ok(ServiceOpenFeatures::default())
        }
        fn visit_u64<E>(self, _: u64) -> Result<Self::Value, E> {
            Ok(ServiceOpenFeatures::default())
        }
        fn visit_f64<E>(self, _: f64) -> Result<Self::Value, E> {
            Ok(ServiceOpenFeatures::default())
        }
        fn visit_str<E>(self, _: &str) -> Result<Self::Value, E> {
            Ok(ServiceOpenFeatures::default())
        }
        fn visit_unit<E>(self) -> Result<Self::Value, E> {
            Ok(ServiceOpenFeatures::default())
        }
        fn visit_none<E>(self) -> Result<Self::Value, E> {
            Ok(ServiceOpenFeatures::default())
        }

        fn visit_map<A>(self, mut map: A) -> Result<Self::Value, A::Error>
        where
            A: serde::de::MapAccess<'de>,
        {
            while map.next_entry::<serde::de::IgnoredAny, serde::de::IgnoredAny>()?.is_some() {}
            Ok(ServiceOpenFeatures::default())
        }
    }

    deserializer.deserialize_any(Visitor)
}

pub(super) fn try_decode_opened_marker(
    payload: &[u8],
    expected: Service,
) -> Result<Option<ServiceOpenFeatures>, BridgeError> {
    let Ok(marker) = serde_json::from_slice::<OpenedMarker<'_>>(payload) else {
        return Ok(None);
    };
    if !matches!(marker.kind.as_deref(), Some("opened") | Some("rejected")) {
        return Ok(None);
    }
    decode_opened(payload, expected).map(Some)
}

pub(crate) fn decode_opened(
    payload: &[u8],
    expected: Service,
) -> Result<ServiceOpenFeatures, BridgeError> {
    let control = serde_json::from_slice::<ServiceControl>(payload)?;
    match control {
        ServiceControl::Opened { service } if service == expected => {
            let features = serde_json::from_slice::<OpenedFeatures>(payload)
                .map(|parsed| parsed.features)
                .unwrap_or_default();
            Ok(features)
        }
        ServiceControl::Rejected { message, .. } => Err(BridgeError::Rejected(message)),
        _ => Err(BridgeError::Rejected("invalid service-open response".into())),
    }
}
