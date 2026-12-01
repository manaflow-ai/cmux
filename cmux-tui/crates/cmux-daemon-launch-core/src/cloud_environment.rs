//! Stubbed Cloud environment launch read (Cloud VM crates removed).

use crate::Env;
use serde::{Deserialize, Serialize};
use serde_json::Value;

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Launch {
    pub bundle_id: String,
    pub home: String,
    #[serde(default)]
    pub arguments: Vec<String>,
    #[serde(default)]
    pub environment: Env,
}

#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum Read {
    Selection(Box<Value>),
    Fetch,
    Error(String),
}

pub fn launch_read(_launch: &Launch) -> Read {
    Read::Error("cloud environment is not enabled".to_owned())
}
