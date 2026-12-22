//! The values that cross the binding.

use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};

/// Everything the app can do right now.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct Catalog {
    pub actions: Vec<Action>,
    /// What a `{slot}` in a phrase can name, by slot.
    #[serde(default)]
    pub entities: BTreeMap<String, Vec<Entity>>,
}

/// One thing the app does.
///
/// A phrase is words, `(a|b c)` for alternatives, `[a|b]` for optional words and `{slot}` for a
/// named thing. Two slots are built in: `{number}` (a digit, number word or ordinal) and `{text}`
/// (the rest of what was said, as it was said; only at a phrase's end).
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct Action {
    pub id: String,
    pub phrases: Vec<String>,
    /// Breaks a near tie between two actions: the higher one wins ("open terminal" with a terminal
    /// tab up is the tab, not Terminal's settings).
    #[serde(default)]
    pub priority: i32,
}

/// Something a phrase can name.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Entity {
    pub id: String,
    pub name: String,
    #[serde(default)]
    pub aliases: Vec<String>,
}

/// What a slot was filled with.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum Argument {
    Entity { id: String, name: String },
    Number { value: i64 },
    Text { value: String },
}

/// An action to run with its slots filled.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Match {
    pub action: String,
    #[serde(default)]
    pub arguments: BTreeMap<String, Argument>,
    /// 0 to 1.
    pub score: f32,
}

/// One of several equal readings.
pub type Candidate = Match;

/// What a transcript asks for.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum Outcome {
    /// Run this. `rest` is a further command said in the same breath ("open web, then scroll to the
    /// bottom"): resolve it after this one ran, against the catalog the app has then.
    Run {
        #[serde(flatten)]
        found: Match,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        rest: Option<String>,
    },
    /// Two or more equal readings, best first: the person picks.
    Choose { candidates: Vec<Candidate> },
    /// Voice does not do this at all: it closes, deletes, sends, stops, approves or changes
    /// something. `word` is what was heard ("delete"). No part of the transcript runs.
    Refused { word: String },
    /// Nothing the app offers.
    Unknown,
    /// Only fillers or silence: nothing was asked.
    Empty,
    /// The catalog could not be read.
    Invalid { reason: String },
}
