//! Low-bloat wire deserializer for [`Request`] and the 319-variant [`Command`] enum.
//!
//! Deriving `#[serde(tag = "cmd")]` on a 319-variant enum AND flattening it inside
//! `Request` (`#[serde(flatten)]`) forces `serde_derive` to buffer every field into
//! `serde::__private::de::Content` and monomorphize 319 `ContentDeserializer` +
//! `FlatMapDeserializer` instantiations across every concrete deserializer (`&mut
//! serde_json::Deserializer`, `serde_json::Value`, `FlatMapDeserializer`). That single
//! derived impl accounted for ~469k lines of LLVM IR.
//!
//! Instead, `Command` derives externally-tagged `Deserialize` (`#[serde(rename_all =
//! "kebab-case")]`, no `tag = "cmd"`), and [`Request`] + [`Command::deserialize_tagged_map`]
//! parse one concrete `serde_json::Map<String, Value>`, pull `"cmd"` out once, and dispatch
//! into `Command::deserialize` through [`TaggedObjectDeserializer`]. That keeps `enum Command`
//! untouched for `check-sdk-schema.py` / `check-spec-inventory.py` and preserves every byte of
//! the JSON wire format while monomorphizing `Command::deserialize` only once with zero
//! `Content` buffering.

use serde::Deserialize;
use serde::de::{self, DeserializeSeed, Deserializer, EnumAccess, IntoDeserializer, VariantAccess, Visitor};
use serde_json::{Map, Value};

use super::{Command, Request};

impl<'de> Deserialize<'de> for Request {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let mut map = Map::<String, Value>::deserialize(deserializer)?;
        let id = map.remove("id").filter(|value| !value.is_null());
        let cmd = Command::deserialize_tagged_map(map).map_err(de::Error::custom)?;
        Ok(Request { id, cmd, remote_line: None })
    }
}

impl Command {
    /// Deserializes an internally-tagged `{"cmd": "...", ...}` JSON object into a `Command`
    /// using `Command`'s externally-tagged `Deserialize` impl via [`TaggedObjectDeserializer`].
    pub(super) fn deserialize_tagged_map(
        mut map: Map<String, Value>,
    ) -> Result<Self, serde_json::Error> {
        let cmd_value = map.remove("cmd").ok_or_else(|| de::Error::missing_field("cmd"))?;
        let cmd = match cmd_value {
            Value::String(s) => s,
            Value::Null => {
                return Err(de::Error::invalid_type(de::Unexpected::Unit, &"a string"));
            }
            Value::Bool(b) => {
                return Err(de::Error::invalid_type(de::Unexpected::Bool(b), &"a string"));
            }
            Value::Number(_) => {
                return Err(de::Error::invalid_type(de::Unexpected::Other("number"), &"a string"));
            }
            Value::Array(_) => {
                return Err(de::Error::invalid_type(de::Unexpected::Seq, &"a string"));
            }
            Value::Object(_) => {
                return Err(de::Error::invalid_type(de::Unexpected::Map, &"a string"));
            }
        };
        Command::deserialize(TaggedObjectDeserializer { cmd, map })
    }

    #[cfg(test)]
    pub(super) fn from_wire_value(value: Value) -> Result<Self, serde_json::Error> {
        let map = Map::<String, Value>::deserialize(value)?;
        Self::deserialize_tagged_map(map)
    }

    #[cfg(test)]
    pub(super) fn from_wire_str(line: &str) -> Result<Self, serde_json::Error> {
        let map: Map<String, Value> = serde_json::from_str(line)?;
        Self::deserialize_tagged_map(map)
    }
}

/// Adapts an already-split `(cmd, remaining_fields)` JSON object to `serde`'s externally-tagged
/// enum protocol so `Command`'s derived `Deserialize` runs once on a single concrete type with no
/// `serde::__private::de::Content` buffering.
struct TaggedObjectDeserializer {
    cmd: String,
    map: Map<String, Value>,
}

impl<'de> Deserializer<'de> for TaggedObjectDeserializer {
    type Error = serde_json::Error;

    fn deserialize_any<V: Visitor<'de>>(self, _visitor: V) -> Result<V::Value, Self::Error> {
        Err(de::Error::custom("TaggedObjectDeserializer only supports enum deserialization"))
    }

    fn deserialize_enum<V: Visitor<'de>>(
        self,
        _name: &'static str,
        _variants: &'static [&'static str],
        visitor: V,
    ) -> Result<V::Value, Self::Error> {
        visitor.visit_enum(self)
    }

    serde::forward_to_deserialize_any! {
        bool i8 i16 i32 i64 i128 u8 u16 u32 u64 u128 f32 f64 char str string
        bytes byte_buf option unit unit_struct newtype_struct seq tuple
        tuple_struct map struct identifier ignored_any
    }
}

impl<'de> EnumAccess<'de> for TaggedObjectDeserializer {
    type Error = serde_json::Error;
    type Variant = TaggedVariantAccess;

    fn variant_seed<V: DeserializeSeed<'de>>(
        self,
        seed: V,
    ) -> Result<(V::Value, Self::Variant), Self::Error> {
        let variant = seed.deserialize(self.cmd.into_deserializer())?;
        Ok((variant, TaggedVariantAccess { map: self.map }))
    }
}

struct TaggedVariantAccess {
    map: Map<String, Value>,
}

impl<'de> VariantAccess<'de> for TaggedVariantAccess {
    type Error = serde_json::Error;

    fn unit_variant(self) -> Result<(), Self::Error> {
        // Matches `#[serde(tag = "cmd")]` without `deny_unknown_fields`: extra fields on a unit
        // variant are ignored.
        Ok(())
    }

    fn newtype_variant_seed<T: DeserializeSeed<'de>>(
        self,
        seed: T,
    ) -> Result<T::Value, Self::Error> {
        seed.deserialize(Value::Object(self.map))
    }

    fn tuple_variant<V: Visitor<'de>>(
        self,
        _len: usize,
        _visitor: V,
    ) -> Result<V::Value, Self::Error> {
        Err(de::Error::invalid_type(de::Unexpected::Map, &"tuple variant"))
    }

    fn struct_variant<V: Visitor<'de>>(
        self,
        _fields: &'static [&'static str],
        visitor: V,
    ) -> Result<V::Value, Self::Error> {
        Value::Object(self.map).deserialize_map(visitor)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn request_deserializes_id_variants_and_unit_newtype_struct_commands() {
        // Unit variant with numeric id and extra ignored field.
        let req: Request = serde_json::from_str(
            r#"{"id":42,"cmd":"browser-host-provider","future_ignored":true}"#,
        )
        .unwrap();
        assert_eq!(req.id, Some(json!(42)));
        assert!(matches!(req.cmd, Command::BrowserHostProvider));

        // Null id becomes None (same as Option<Value> derive).
        let req: Request = serde_json::from_value(json!({
            "id": null,
            "cmd": "identify",
            "revisions": true
        }))
        .unwrap();
        assert_eq!(req.id, None);
        assert!(matches!(
            req.cmd,
            Command::Identify { machine_metadata: false, revisions: true, restore_progress: false }
        ));

        // Absent id becomes None; string id is preserved.
        let req: Request = serde_json::from_value(json!({
            "id": "req-1",
            "cmd": "release-workspace-names"
        }))
        .unwrap();
        assert_eq!(req.id, Some(json!("req-1")));
        assert!(matches!(req.cmd, Command::ReleaseWorkspaceNames {}));

        // Struct variant with present_nullable (absent vs null vs value).
        let req: Request = serde_json::from_value(json!({
            "cmd": "update-workspace-group",
            "group": "g1",
            "color": null
        }))
        .unwrap();
        match req.cmd {
            Command::UpdateWorkspaceGroup { group, name, color, collapsed } => {
                assert_eq!(group, "g1");
                assert_eq!(name, None);
                assert_eq!(color, Some(None));
                assert_eq!(collapsed, None);
            }
            _ => panic!("expected UpdateWorkspaceGroup"),
        }

        // Struct variant with inner #[serde(flatten)] (MutationRequest).
        let req: Request = serde_json::from_value(json!({
            "id": 7,
            "cmd": "close-workspace",
            "workspace": 3,
            "end_terminals": true,
            "if_empty": true
        }))
        .unwrap();
        assert_eq!(req.id, Some(json!(7)));
        match req.cmd {
            Command::CloseWorkspace { workspace, end_terminals, if_empty, .. } => {
                assert_eq!(workspace, Some(3));
                assert!(end_terminals);
                assert!(if_empty);
            }
            _ => panic!("expected CloseWorkspace"),
        }

        // Newtype variant with deny_unknown_fields refuses unknown fields.
        assert!(
            serde_json::from_value::<Request>(json!({
                "id": 1,
                "cmd": "cloud-mux-subscribe",
                "agent": "forbidden"
            }))
            .is_err()
        );
        assert!(
            serde_json::from_value::<Request>(json!({
                "id": 1,
                "cmd": "cloud-mux-subscribe"
            }))
            .is_ok()
        );

        // Boxed newtype variant.
        let req: Request = serde_json::from_value(json!({
            "id": 9,
            "cmd": "create-surface-with-receipt",
            "operation": "terminal.create",
            "origin": "user",
            "receipt": "rcpt-1"
        }))
        .unwrap();
        assert!(matches!(req.cmd, Command::CreateSurfaceWithReceipt(_)));
    }

    #[test]
    fn request_errors_match_tagged_enum_contract() {
        // Missing cmd.
        let err = serde_json::from_str::<Request>(r#"{"id":1}"#).err().unwrap().to_string();
        assert!(err.contains("missing field `cmd`"), "{err}");

        // Non-string cmd.
        assert!(serde_json::from_value::<Request>(json!({"cmd": 123})).is_err());
        assert!(serde_json::from_value::<Request>(json!({"cmd": null})).is_err());

        // Non-object JSON.
        assert!(serde_json::from_str::<Request>("[]").is_err());
        assert!(serde_json::from_str::<Request>("123").is_err());

        // Unknown command lists every variant name after "expected one of ".
        let err = Command::from_wire_value(json!({"cmd": "__no_such_command__"}))
            .err()
            .unwrap()
            .to_string();
        let list = err.split("expected one of ").nth(1).expect("expected one of list");
        let variants: Vec<&str> =
            list.split(", ").map(|name| name.trim().trim_matches('`')).collect();
        assert!(variants.len() >= 319, "got {} variants", variants.len());
        assert!(variants.contains(&"identify"));
        assert!(variants.contains(&"close-workspace"));
        assert!(variants.contains(&"cloud-mux-subscribe"));
    }

    #[test]
    fn every_schema_command_is_recognized_by_tagged_deserializer() {
        let schema: Value =
            serde_json::from_str(include_str!("../../../../spec/sdk-schema.json")).unwrap();
        let commands = schema["commands"].as_object().unwrap();
        assert!(commands.len() >= 300);
        for name in commands.keys() {
            let err_or_ok = Command::from_wire_value(json!({ "cmd": name }));
            if let Err(err) = err_or_ok {
                let text = err.to_string();
                assert!(
                    !text.contains("unknown variant"),
                    "command {name:?} was not recognized: {text}"
                );
            }
        }
    }
}
