//! Zero-DOM streaming JSON deserializers for `simctl list devices -j` and
//! `devicectl list devices --json-output -`, skipping unused fields without
//! constructing a `serde_json::Value` tree.
use super::{PhoneDevice, PhoneDeviceState, Unreadable, ios_runtime, prefixed_id, simulator_model};
use serde::Deserialize;
use serde::de::{self, DeserializeSeed, Deserializer, IgnoredAny, MapAccess, SeqAccess, Visitor};
use std::borrow::Cow;
use std::fmt::{self, Write as _};

macro_rules! ignore_scalar_json {
    ($self:ident => $ret:expr) => {
        fn visit_i64<E: de::Error>($self, _: i64) -> Result<Self::Value, E> {
            Ok($ret)
        }
        fn visit_u64<E: de::Error>($self, _: u64) -> Result<Self::Value, E> {
            Ok($ret)
        }
        fn visit_f64<E: de::Error>($self, _: f64) -> Result<Self::Value, E> {
            Ok($ret)
        }
        fn visit_unit<E: de::Error>($self) -> Result<Self::Value, E> {
            Ok($ret)
        }
        fn visit_none<E: de::Error>($self) -> Result<Self::Value, E> {
            Ok($ret)
        }
    };
    ($ret:expr) => {
        ignore_scalar_json!(self => $ret);
    };
}

macro_rules! ignore_bool_and_str_json {
    ($self:ident => $ret:expr) => {
        fn visit_bool<E: de::Error>($self, _: bool) -> Result<Self::Value, E> {
            Ok($ret)
        }
        fn visit_str<E: de::Error>($self, _: &str) -> Result<Self::Value, E> {
            Ok($ret)
        }
    };
    ($ret:expr) => {
        ignore_bool_and_str_json!(self => $ret);
    };
}

macro_rules! ignore_seq_json {
    ($self:ident => $ret:expr) => {
        fn visit_seq<A: SeqAccess<'de>>($self, mut seq: A) -> Result<Self::Value, A::Error> {
            while seq.next_element::<IgnoredAny>()?.is_some() {}
            Ok($ret)
        }
    };
    ($ret:expr) => {
        ignore_seq_json!(self => $ret);
    };
}

macro_rules! ignore_map_json {
    ($ret:expr) => {
        fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
            while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
            Ok($ret)
        }
    };
}

/// Accepts any JSON value, keeping it only when it is a string (matching
/// `value.get(key).and_then(Value::as_str)` without building a DOM).
pub(crate) struct OptStr<'a>(pub(crate) Option<Cow<'a, str>>);

impl<'de> Deserialize<'de> for OptStr<'de> {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct OptStrVisitor;
        impl<'de> Visitor<'de> for OptStrVisitor {
            type Value = OptStr<'de>;

            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("any JSON value")
            }

            fn visit_borrowed_str<E: de::Error>(self, v: &'de str) -> Result<Self::Value, E> {
                Ok(OptStr(Some(Cow::Borrowed(v))))
            }

            fn visit_str<E: de::Error>(self, v: &str) -> Result<Self::Value, E> {
                Ok(OptStr(Some(Cow::Owned(v.to_owned()))))
            }

            fn visit_string<E: de::Error>(self, v: String) -> Result<Self::Value, E> {
                Ok(OptStr(Some(Cow::Owned(v))))
            }

            fn visit_bool<E: de::Error>(self, _: bool) -> Result<Self::Value, E> {
                Ok(OptStr(None))
            }

            ignore_scalar_json!(OptStr(None));
            ignore_seq_json!(OptStr(None));
            ignore_map_json!(OptStr(None));
        }
        deserializer.deserialize_any(OptStrVisitor)
    }
}

struct OptBool(Option<bool>);

impl<'de> Deserialize<'de> for OptBool {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct OptBoolVisitor;
        impl<'de> Visitor<'de> for OptBoolVisitor {
            type Value = OptBool;

            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("any JSON value")
            }

            fn visit_bool<E: de::Error>(self, v: bool) -> Result<Self::Value, E> {
                Ok(OptBool(Some(v)))
            }

            fn visit_str<E: de::Error>(self, _: &str) -> Result<Self::Value, E> {
                Ok(OptBool(None))
            }

            ignore_scalar_json!(OptBool(None));
            ignore_seq_json!(OptBool(None));
            ignore_map_json!(OptBool(None));
        }
        deserializer.deserialize_any(OptBoolVisitor)
    }
}

struct IsStr(bool);

impl<'de> Deserialize<'de> for IsStr {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct IsStrVisitor;
        impl<'de> Visitor<'de> for IsStrVisitor {
            type Value = IsStr;

            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("any JSON value")
            }

            fn visit_str<E: de::Error>(self, _: &str) -> Result<Self::Value, E> {
                Ok(IsStr(true))
            }

            fn visit_bool<E: de::Error>(self, _: bool) -> Result<Self::Value, E> {
                Ok(IsStr(false))
            }

            ignore_scalar_json!(IsStr(false));
            ignore_seq_json!(IsStr(false));
            ignore_map_json!(IsStr(false));
        }
        deserializer.deserialize_any(IsStrVisitor)
    }
}

#[derive(Clone, Copy)]
struct ExtractField<S> {
    key: &'static str,
    seed: S,
    missing: &'static str,
}

impl<'de, T, S> Visitor<'de> for ExtractField<S>
where
    S: Copy + DeserializeSeed<'de, Value = Result<T, &'static str>>,
{
    type Value = Result<T, &'static str>;

    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("a JSON object")
    }

    fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
        let mut found = None;
        while let Some(key) = map.next_key::<Cow<'de, str>>()? {
            if key.as_ref() == self.key {
                found = Some(map.next_value_seed(self.seed)?);
            } else {
                let _ = map.next_value::<IgnoredAny>()?;
            }
        }
        Ok(found.unwrap_or(Err(self.missing)))
    }

    ignore_scalar_json!(self => Err(self.missing));
    ignore_bool_and_str_json!(self => Err(self.missing));
    ignore_seq_json!(self => Err(self.missing));
}

impl<'de, T, S> DeserializeSeed<'de> for ExtractField<S>
where
    S: Copy + DeserializeSeed<'de, Value = Result<T, &'static str>>,
{
    type Value = Result<T, &'static str>;

    fn deserialize<D: Deserializer<'de>>(self, deserializer: D) -> Result<Self::Value, D::Error> {
        deserializer.deserialize_any(self)
    }
}

fn format_ios_version(runtime: &[i64]) -> String {
    let mut out = String::with_capacity(4 + runtime.len() * 3);
    out.push_str("iOS ");
    for (idx, part) in runtime.iter().enumerate() {
        if idx > 0 {
            out.push('.');
        }
        let _ = write!(out, "{part}");
    }
    out
}

pub(super) struct SimctlParsed {
    pub(super) phones: Vec<(PhoneDevice, usize)>,
    pub(super) runtimes: Vec<Vec<i64>>,
}

struct SimctlEntrySeed<'a>(&'a str);

impl<'de> Visitor<'de> for SimctlEntrySeed<'_> {
    type Value = Result<PhoneDevice, &'static str>;

    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("a simctl device object")
    }

    fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
        let mut udid: Option<Cow<'de, str>> = None;
        let mut name: Option<Cow<'de, str>> = None;
        let mut state: Option<Cow<'de, str>> = None;
        let mut is_available: Option<bool> = None;
        let mut availability_error: Option<Cow<'de, str>> = None;
        let mut device_type_id: Option<Cow<'de, str>> = None;
        while let Some(key) = map.next_key::<Cow<'de, str>>()? {
            match key.as_ref() {
                "udid" => udid = map.next_value::<OptStr<'de>>()?.0,
                "name" => name = map.next_value::<OptStr<'de>>()?.0,
                "state" => state = map.next_value::<OptStr<'de>>()?.0,
                "isAvailable" => is_available = map.next_value::<OptBool>()?.0,
                "availabilityError" => {
                    availability_error = map.next_value::<OptStr<'de>>()?.0;
                }
                "deviceTypeIdentifier" => {
                    device_type_id = map.next_value::<OptStr<'de>>()?.0;
                }
                _ => {
                    let _ = map.next_value::<IgnoredAny>()?;
                }
            }
        }
        let Some(udid) = udid else { return Ok(Err("missing udid")) };
        let Some(name) = name else { return Ok(Err("missing name")) };
        let Some(state) = state else { return Ok(Err("missing state")) };
        let device_state = if is_available == Some(false) {
            PhoneDeviceState::Unavailable {
                reason: availability_error
                    .map_or_else(|| "unavailable".to_owned(), Cow::into_owned),
            }
        } else {
            match state.as_ref() {
                "Booted" => PhoneDeviceState::Ready,
                "Booting" => PhoneDeviceState::Booting,
                _ => PhoneDeviceState::Shutdown,
            }
        };
        let model = simulator_model(device_type_id.as_deref(), &name);
        Ok(Ok(PhoneDevice {
            id: prefixed_id("sim", &udid),
            name: name.into_owned(),
            model,
            os_version: self.0.to_owned(),
            state: device_state,
            transport: None,
        }))
    }

    ignore_scalar_json!(Err("missing udid"));
    ignore_bool_and_str_json!(Err("missing udid"));
    ignore_seq_json!(Err("missing udid"));
}

impl<'de> DeserializeSeed<'de> for SimctlEntrySeed<'_> {
    type Value = Result<PhoneDevice, &'static str>;

    fn deserialize<D: Deserializer<'de>>(self, deserializer: D) -> Result<Self::Value, D::Error> {
        deserializer.deserialize_any(self)
    }
}

struct ValidateSimctlEntry(Result<(), &'static str>);

impl<'de> Deserialize<'de> for ValidateSimctlEntry {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct ValidateVisitor;
        impl<'de> Visitor<'de> for ValidateVisitor {
            type Value = ValidateSimctlEntry;

            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a simctl device object")
            }

            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut has_udid = false;
                let mut has_name = false;
                let mut has_state = false;
                while let Some(key) = map.next_key::<Cow<'de, str>>()? {
                    match key.as_ref() {
                        "udid" => has_udid = map.next_value::<IsStr>()?.0,
                        "name" => has_name = map.next_value::<IsStr>()?.0,
                        "state" => has_state = map.next_value::<IsStr>()?.0,
                        _ => {
                            let _ = map.next_value::<IgnoredAny>()?;
                        }
                    }
                }
                let res = if !has_udid {
                    Err("missing udid")
                } else if !has_name {
                    Err("missing name")
                } else if !has_state {
                    Err("missing state")
                } else {
                    Ok(())
                };
                Ok(ValidateSimctlEntry(res))
            }

            ignore_scalar_json!(ValidateSimctlEntry(Err("missing udid")));
            ignore_bool_and_str_json!(ValidateSimctlEntry(Err("missing udid")));
            ignore_seq_json!(ValidateSimctlEntry(Err("missing udid")));
        }
        deserializer.deserialize_any(ValidateVisitor)
    }
}

struct SimctlRuntimeEntriesSeed<'a> {
    ios_version: Option<Vec<i64>>,
    parsed: &'a mut SimctlParsed,
}

impl<'de> Visitor<'de> for SimctlRuntimeEntriesSeed<'_> {
    type Value = Result<(), &'static str>;

    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("a list of simctl devices")
    }

    fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
        let mut err = None;
        if let Some(runtime) = self.ios_version {
            let os_version = format_ios_version(&runtime);
            let runtime_idx = self.parsed.runtimes.len();
            self.parsed.runtimes.push(runtime);
            while let Some(res) = seq.next_element_seed(SimctlEntrySeed(&os_version))? {
                match res {
                    Ok(device) => self.parsed.phones.push((device, runtime_idx)),
                    Err(msg) => {
                        err.get_or_insert(msg);
                    }
                }
            }
        } else {
            while let Some(ValidateSimctlEntry(res)) = seq.next_element()? {
                if let Err(msg) = res {
                    err.get_or_insert(msg);
                }
            }
        }
        Ok(err.map_or(Ok(()), Err))
    }

    ignore_scalar_json!(Err("devices is not a list"));
    ignore_bool_and_str_json!(Err("devices is not a list"));
    ignore_map_json!(Err("devices is not a list"));
}

impl<'de> DeserializeSeed<'de> for SimctlRuntimeEntriesSeed<'_> {
    type Value = Result<(), &'static str>;

    fn deserialize<D: Deserializer<'de>>(self, deserializer: D) -> Result<Self::Value, D::Error> {
        deserializer.deserialize_any(self)
    }
}

#[derive(Clone, Copy)]
struct SimctlDevicesSeed;

impl<'de> Visitor<'de> for SimctlDevicesSeed {
    type Value = Result<SimctlParsed, &'static str>;

    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("a map of runtimes to device lists")
    }

    fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
        let mut parsed = SimctlParsed { phones: Vec::new(), runtimes: Vec::new() };
        let mut err = None;
        while let Some(runtime_id) = map.next_key::<Cow<'de, str>>()? {
            let res = map.next_value_seed(SimctlRuntimeEntriesSeed {
                ios_version: ios_runtime(&runtime_id),
                parsed: &mut parsed,
            })?;
            if let Err(msg) = res {
                err.get_or_insert(msg);
            }
        }
        Ok(err.map_or(Ok(parsed), Err))
    }

    ignore_scalar_json!(Err("missing devices"));
    ignore_bool_and_str_json!(Err("missing devices"));
    ignore_seq_json!(Err("missing devices"));
}

impl<'de> DeserializeSeed<'de> for SimctlDevicesSeed {
    type Value = Result<SimctlParsed, &'static str>;

    fn deserialize<D: Deserializer<'de>>(self, deserializer: D) -> Result<Self::Value, D::Error> {
        deserializer.deserialize_any(self)
    }
}

pub(super) fn parse_simctl(json: &[u8]) -> Result<SimctlParsed, Unreadable> {
    let mut de = serde_json::Deserializer::from_slice(json);
    let parsed =
        ExtractField { key: "devices", seed: SimctlDevicesSeed, missing: "missing devices" }
            .deserialize(&mut de)
            .map_err(|error| Unreadable(error.to_string()))?;
    de.end().map_err(|error| Unreadable(error.to_string()))?;
    parsed.map_err(|msg| Unreadable(msg.to_owned()))
}

#[derive(Default)]
struct DevicectlSub<'a> {
    present: bool,
    a: Option<Cow<'a, str>>,
    b: Option<Cow<'a, str>>,
    c: Option<Cow<'a, str>>,
    d: Option<Cow<'a, str>>,
    e: Option<Cow<'a, str>>,
}

struct DevicectlSubSeed(
    Option<&'static str>,
    Option<&'static str>,
    Option<&'static str>,
    Option<&'static str>,
    Option<&'static str>,
);

impl<'de> Visitor<'de> for DevicectlSubSeed {
    type Value = DevicectlSub<'de>;

    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("a devicectl property map")
    }

    fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
        let mut out = DevicectlSub { present: true, ..Default::default() };
        while let Some(key) = map.next_key::<Cow<'de, str>>()? {
            let k = Some(key.as_ref());
            if k == self.0 {
                out.a = map.next_value::<OptStr<'de>>()?.0;
            } else if k == self.1 {
                out.b = map.next_value::<OptStr<'de>>()?.0;
            } else if k == self.2 {
                out.c = map.next_value::<OptStr<'de>>()?.0;
            } else if k == self.3 {
                out.d = map.next_value::<OptStr<'de>>()?.0;
            } else if k == self.4 {
                out.e = map.next_value::<OptStr<'de>>()?.0;
            } else {
                let _ = map.next_value::<IgnoredAny>()?;
            }
        }
        Ok(out)
    }

    ignore_scalar_json!(DevicectlSub::default());
    ignore_bool_and_str_json!(DevicectlSub::default());
    ignore_seq_json!(DevicectlSub::default());
}

impl<'de> DeserializeSeed<'de> for DevicectlSubSeed {
    type Value = DevicectlSub<'de>;

    fn deserialize<D: Deserializer<'de>>(self, deserializer: D) -> Result<Self::Value, D::Error> {
        deserializer.deserialize_any(self)
    }
}

struct DevicectlEntry(Result<Option<PhoneDevice>, &'static str>);

impl<'de> Deserialize<'de> for DevicectlEntry {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct EntryVisitor;
        impl<'de> Visitor<'de> for EntryVisitor {
            type Value = DevicectlEntry;

            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a devicectl device object")
            }

            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut identifier: Option<Cow<'de, str>> = None;
                let mut hardware = DevicectlSub::default();
                let mut connection = DevicectlSub::default();
                let mut properties = DevicectlSub::default();
                while let Some(key) = map.next_key::<Cow<'de, str>>()? {
                    match key.as_ref() {
                        "identifier" => identifier = map.next_value::<OptStr<'de>>()?.0,
                        "hardwareProperties" => {
                            hardware = map.next_value_seed(DevicectlSubSeed(
                                Some("reality"),
                                Some("platform"),
                                Some("marketingName"),
                                Some("deviceType"),
                                Some("udid"),
                            ))?;
                        }
                        "connectionProperties" => {
                            connection = map.next_value_seed(DevicectlSubSeed(
                                Some("pairingState"),
                                Some("transportType"),
                                None,
                                None,
                                None,
                            ))?;
                        }
                        "deviceProperties" => {
                            properties = map.next_value_seed(DevicectlSubSeed(
                                Some("name"),
                                Some("osVersionNumber"),
                                None,
                                None,
                                None,
                            ))?;
                        }
                        _ => {
                            let _ = map.next_value::<IgnoredAny>()?;
                        }
                    }
                }
                let Some(identifier) = identifier else {
                    return Ok(DevicectlEntry(Err("missing identifier")));
                };
                if !hardware.present
                    || hardware.a.as_deref() != Some("physical")
                    || !matches!(hardware.b.as_deref(), Some("iOS") | Some("iPadOS"))
                {
                    return Ok(DevicectlEntry(Ok(None)));
                }
                // devicectl opens the tunnel on demand, so a paired device counts as
                // ready; a far-away one fails at its first command with the tool's error.
                let connected = connection.a.as_deref() == Some("paired");
                let transport = match connection.b.as_deref() {
                    Some("wired") => Some("usb".to_owned()),
                    Some("localNetwork") => Some("wifi".to_owned()),
                    _ => None,
                };
                let model =
                    hardware.c.or(hardware.d).map_or_else(|| "iPhone".to_owned(), Cow::into_owned);
                let raw = hardware.e.as_deref().unwrap_or(&identifier);
                let name = properties.a.map_or_else(|| model.clone(), Cow::into_owned);
                let os_ver = properties.b.as_deref().unwrap_or("?");
                let mut os_version = String::with_capacity(4 + os_ver.len());
                os_version.push_str("iOS ");
                os_version.push_str(os_ver);
                Ok(DevicectlEntry(Ok(Some(PhoneDevice {
                    id: prefixed_id("dev", raw),
                    name,
                    model,
                    os_version,
                    state: if connected {
                        PhoneDeviceState::Ready
                    } else {
                        PhoneDeviceState::Disconnected
                    },
                    transport,
                }))))
            }

            ignore_scalar_json!(DevicectlEntry(Err("missing identifier")));
            ignore_bool_and_str_json!(DevicectlEntry(Err("missing identifier")));
            ignore_seq_json!(DevicectlEntry(Err("missing identifier")));
        }
        deserializer.deserialize_any(EntryVisitor)
    }
}

#[derive(Clone, Copy)]
struct DevicectlListSeed;

impl<'de> Visitor<'de> for DevicectlListSeed {
    type Value = Result<Vec<PhoneDevice>, &'static str>;

    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("a list of devicectl devices")
    }

    fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
        let mut phones = Vec::new();
        let mut err = None;
        while let Some(DevicectlEntry(res)) = seq.next_element()? {
            match res {
                Ok(Some(device)) => phones.push(device),
                Ok(None) => {}
                Err(msg) => {
                    err.get_or_insert(msg);
                }
            }
        }
        Ok(err.map_or(Ok(phones), Err))
    }

    ignore_scalar_json!(Err("missing result.devices"));
    ignore_bool_and_str_json!(Err("missing result.devices"));
    ignore_map_json!(Err("missing result.devices"));
}

impl<'de> DeserializeSeed<'de> for DevicectlListSeed {
    type Value = Result<Vec<PhoneDevice>, &'static str>;

    fn deserialize<D: Deserializer<'de>>(self, deserializer: D) -> Result<Self::Value, D::Error> {
        deserializer.deserialize_any(self)
    }
}

pub(super) fn parse_devicectl(json: &[u8]) -> Result<Vec<PhoneDevice>, Unreadable> {
    let mut de = serde_json::Deserializer::from_slice(json);
    let parsed = ExtractField {
        key: "result",
        seed: ExtractField {
            key: "devices",
            seed: DevicectlListSeed,
            missing: "missing result.devices",
        },
        missing: "missing result.devices",
    }
    .deserialize(&mut de)
    .map_err(|error| Unreadable(error.to_string()))?;
    de.end().map_err(|error| Unreadable(error.to_string()))?;
    parsed.map_err(|msg| Unreadable(msg.to_owned()))
}
