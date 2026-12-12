use crate::wire::PROTOCOL_VERSION;
use serde::de::Error as DeError;
use serde::ser::SerializeMap;
use serde::{Deserialize, Deserializer, Serialize, Serializer};
use serde_json::{Map, Value};

/// Machine-readable descriptor for a single RPC method.
///
/// Exported dynamically via `methods.list` for runtime CLI help, shell completions,
/// and Swift/TypeScript bindings (eliminating fragile regex source scraping).
#[derive(Debug, Clone, PartialEq)]
pub struct MethodSpec {
    pub name: String,
    pub group: String,
    pub summary: String,
    pub params_schema: Value,
    pub result_schema: Option<Value>,
}

impl MethodSpec {
    pub fn new(
        name: impl Into<String>,
        group: impl Into<String>,
        summary: impl Into<String>,
        params_schema: Value,
    ) -> Self {
        Self {
            name: name.into(),
            group: group.into(),
            summary: summary.into(),
            params_schema,
            result_schema: None,
        }
    }

    pub fn with_result_schema(mut self, schema: Value) -> Self {
        self.result_schema = Some(schema);
        self
    }
}

impl Serialize for MethodSpec {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let len = if self.result_schema.is_some() { 5 } else { 4 };
        let mut map = serializer.serialize_map(Some(len))?;
        map.serialize_entry("name", &self.name)?;
        map.serialize_entry("group", &self.group)?;
        map.serialize_entry("summary", &self.summary)?;
        map.serialize_entry("params_schema", &self.params_schema)?;
        if let Some(ref rs) = self.result_schema {
            map.serialize_entry("result_schema", rs)?;
        }
        map.end()
    }
}

impl<'de> Deserialize<'de> for MethodSpec {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let mut obj = Map::<String, Value>::deserialize(deserializer)?;
        let name = take_str(&mut obj, "name")?;
        let group = take_str(&mut obj, "group")?;
        let summary = take_str(&mut obj, "summary")?;
        let params_schema = obj
            .remove("params_schema")
            .ok_or_else(|| D::Error::missing_field("params_schema"))?;
        let result_schema = obj.remove("result_schema").filter(|v| !v.is_null());
        Ok(Self {
            name,
            group,
            summary,
            params_schema,
            result_schema,
        })
    }
}

/// Complete sorted protocol catalog exported by `cmuxd`.
#[derive(Debug, Clone, PartialEq)]
pub struct ProtocolCatalog {
    pub protocol_version: u32,
    pub daemon: String,
    pub methods: Vec<MethodSpec>,
}

impl ProtocolCatalog {
    pub fn new(mut methods: Vec<MethodSpec>) -> Self {
        methods.sort_by(|a, b| a.name.cmp(&b.name));
        Self {
            protocol_version: PROTOCOL_VERSION,
            daemon: "cmuxd-v2".to_string(),
            methods,
        }
    }

    pub fn to_pretty_json(&self) -> Result<String, serde_json::Error> {
        serde_json::to_string_pretty(self)
    }
}

impl Serialize for ProtocolCatalog {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let mut map = serializer.serialize_map(Some(3))?;
        map.serialize_entry("protocol_version", &self.protocol_version)?;
        map.serialize_entry("daemon", &self.daemon)?;
        map.serialize_entry("methods", &self.methods)?;
        map.end()
    }
}

impl<'de> Deserialize<'de> for ProtocolCatalog {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let mut obj = Map::<String, Value>::deserialize(deserializer)?;
        let protocol_version = obj
            .remove("protocol_version")
            .and_then(|v| v.as_u64())
            .and_then(|n| u32::try_from(n).ok())
            .ok_or_else(|| D::Error::missing_field("protocol_version"))?;
        let daemon = take_str(&mut obj, "daemon")?;
        let methods_val = obj
            .remove("methods")
            .ok_or_else(|| D::Error::missing_field("methods"))?;
        let methods: Vec<MethodSpec> =
            serde_json::from_value(methods_val).map_err(D::Error::custom)?;
        Ok(Self {
            protocol_version,
            daemon,
            methods,
        })
    }
}

fn take_str<E: DeError>(obj: &mut Map<String, Value>, key: &'static str) -> Result<String, E> {
    match obj.remove(key) {
        Some(Value::String(s)) => Ok(s),
        Some(_) => Err(E::custom(format!("field `{key}` must be a string"))),
        None => Err(E::missing_field(key)),
    }
}
