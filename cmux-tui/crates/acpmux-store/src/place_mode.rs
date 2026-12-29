use serde::{Deserialize, Serialize};
use serde_json::Value;

/// A chat's place mode. On the wire `{"mode": "auto"}`, `{"mode": "cloud"}` or
/// `{"mode": "machine", "machine": ID}`; stored per chat as its pin.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "mode", rename_all = "kebab-case")]
pub enum PlaceMode {
    #[default]
    Auto,
    Cloud,
    Machine {
        #[serde(rename = "machine")]
        id: String,
    },
}

impl PlaceMode {
    /// The mode a picker row sends ([`PlaceMode`]'s wire shape); other keys in `params` are
    /// ignored. `Err` says what is wrong.
    pub fn from_params(params: &Value) -> Result<Self, String> {
        let text = |k: &str| params.get(k).and_then(Value::as_str).map(str::trim);
        match text("mode") {
            Some("auto") => Ok(Self::Auto),
            Some("cloud") => Ok(Self::Cloud),
            Some("machine") => match text("machine") {
                Some(id) if !id.is_empty() => Ok(Self::Machine { id: id.to_owned() }),
                _ => Err("mode machine needs the machine's id (`machine`)".into()),
            },
            Some(other) => Err(format!("mode {other:?} is not auto, cloud or machine")),
            None => Err("mode is missing: auto, cloud or machine".into()),
        }
    }
}
