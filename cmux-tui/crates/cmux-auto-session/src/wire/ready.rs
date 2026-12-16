//! The launch probe run before an AutoCloud handoff is frozen.

use std::path::PathBuf;

use serde::{Deserialize, Serialize};

/// The harness and folder the target machine must be able to launch.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LaunchCheckRequest {
    pub harness: String,
    pub cwd: PathBuf,
}

/// A target machine's terminal launch answer.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LaunchCheck {
    pub ready: bool,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub words: String,
}

impl LaunchCheck {
    pub fn ready() -> Self {
        Self { ready: true, words: String::new() }
    }

    pub fn refused(words: impl Into<String>) -> Self {
        Self { ready: false, words: words.into() }
    }
}
