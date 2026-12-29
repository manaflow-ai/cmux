//! The versioned wire messages that update a [`crate::PlacementTable`]: "placement set",
//! "placement moved" and "placement removed".
//!
//! Lockstep rule: an old reader and a new reader both take each other's messages. So
//! - every message carries `v` (the version its writer speaks); a reader takes any `v`;
//! - unknown fields are ignored (no `deny_unknown_fields`), and every field added after v1 is
//!   `#[serde(default)]`;
//! - an unknown `kind` reads as [`PlacementMessage::Unknown`], which the table ignores, instead
//!   of failing the whole stream.
//!
//! The tests below hold an old reader's shape and a newer writer's shape and check both ways.
use std::fmt;

use serde::de::{self, IgnoredAny, MapAccess, Visitor};
use serde::{Deserialize, Deserializer, Serialize};

use crate::placement::{Applied, Placement};

/// The acpmux request that carries one [`PlacementMessage`] (its params) from cmux to the daemon
/// that hosts the front; the answer is a [`PlacementReply`].
pub const PLACEMENT_METHOD: &str = "_acpmux/tailnet/placement";

/// The version this build writes.
pub const PLACEMENT_MESSAGE_VERSION: u32 = 1;

fn version() -> u32 {
    PLACEMENT_MESSAGE_VERSION
}

/// One placement update, as JSON: `{"kind":"moved","v":1,"workspace":"alpha","placement":{...}}`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum PlacementMessage {
    /// A workspace now runs at `placement` (first placement, or a full replace).
    Set { v: u32, workspace: String, placement: Placement },
    /// A workspace moved to `placement`. Open connections keep their old target; new ones go to
    /// the new one. With `from_generation`, the move applies only over that generation.
    Moved {
        v: u32,
        workspace: String,
        placement: Placement,
        #[serde(skip_serializing_if = "Option::is_none")]
        from_generation: Option<u64>,
    },
    /// A workspace has no placement any more (stopped or deleted).
    Removed { v: u32, workspace: String },
    /// A kind this build does not know (a newer writer's). Ignored.
    Unknown,
}

impl<'de> Deserialize<'de> for PlacementMessage {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        #[derive(Clone, Copy, PartialEq, Eq)]
        enum KindTag {
            Set,
            Moved,
            Removed,
            Unknown,
        }

        impl<'de> Deserialize<'de> for KindTag {
            fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
                struct KindVisitor;

                impl Visitor<'_> for KindVisitor {
                    type Value = KindTag;

                    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                        f.write_str("a placement message kind string")
                    }

                    fn visit_str<E: de::Error>(self, v: &str) -> Result<Self::Value, E> {
                        Ok(match v {
                            "set" => KindTag::Set,
                            "moved" => KindTag::Moved,
                            "removed" => KindTag::Removed,
                            _ => KindTag::Unknown,
                        })
                    }
                }

                deserializer.deserialize_str(KindVisitor)
            }
        }

        enum Field {
            Kind,
            V,
            Workspace,
            Placement,
            FromGeneration,
            Ignore,
        }

        impl<'de> Deserialize<'de> for Field {
            fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
                struct FieldVisitor;

                impl Visitor<'_> for FieldVisitor {
                    type Value = Field;

                    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                        f.write_str("a placement message field name")
                    }

                    fn visit_str<E: de::Error>(self, v: &str) -> Result<Self::Value, E> {
                        Ok(match v {
                            "kind" => Field::Kind,
                            "v" => Field::V,
                            "workspace" => Field::Workspace,
                            "placement" => Field::Placement,
                            "from_generation" => Field::FromGeneration,
                            _ => Field::Ignore,
                        })
                    }
                }

                deserializer.deserialize_identifier(FieldVisitor)
            }
        }

        struct MessageVisitor;

        impl<'de> Visitor<'de> for MessageVisitor {
            type Value = PlacementMessage;

            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a PlacementMessage JSON object")
            }

            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut kind: Option<KindTag> = None;
                let mut v: Option<u32> = None;
                let mut workspace: Option<String> = None;
                let mut placement: Option<Placement> = None;
                let mut from_generation: Option<Option<u64>> = None;

                while let Some(field) = map.next_key::<Field>()? {
                    if kind == Some(KindTag::Unknown) {
                        let _ = map.next_value::<IgnoredAny>()?;
                        continue;
                    }
                    match field {
                        Field::Kind => {
                            if kind.is_some() {
                                return Err(de::Error::duplicate_field("kind"));
                            }
                            kind = Some(map.next_value::<KindTag>()?);
                        }
                        Field::V => {
                            if v.is_some() {
                                return Err(de::Error::duplicate_field("v"));
                            }
                            v = Some(map.next_value::<u32>()?);
                        }
                        Field::Workspace => {
                            if workspace.is_some() {
                                return Err(de::Error::duplicate_field("workspace"));
                            }
                            workspace = Some(map.next_value::<String>()?);
                        }
                        Field::Placement => {
                            if placement.is_some() {
                                return Err(de::Error::duplicate_field("placement"));
                            }
                            placement = Some(map.next_value::<Placement>()?);
                        }
                        Field::FromGeneration => {
                            if from_generation.is_some() {
                                return Err(de::Error::duplicate_field("from_generation"));
                            }
                            from_generation = Some(map.next_value::<Option<u64>>()?);
                        }
                        Field::Ignore => {
                            let _ = map.next_value::<IgnoredAny>()?;
                        }
                    }
                }

                let Some(kind) = kind else {
                    return Err(de::Error::missing_field("kind"));
                };
                match kind {
                    KindTag::Set => Ok(PlacementMessage::Set {
                        v: v.unwrap_or_else(version),
                        workspace: workspace
                            .ok_or_else(|| de::Error::missing_field("workspace"))?,
                        placement: placement
                            .ok_or_else(|| de::Error::missing_field("placement"))?,
                    }),
                    KindTag::Moved => Ok(PlacementMessage::Moved {
                        v: v.unwrap_or_else(version),
                        workspace: workspace
                            .ok_or_else(|| de::Error::missing_field("workspace"))?,
                        placement: placement
                            .ok_or_else(|| de::Error::missing_field("placement"))?,
                        from_generation: from_generation.flatten(),
                    }),
                    KindTag::Removed => Ok(PlacementMessage::Removed {
                        v: v.unwrap_or_else(version),
                        workspace: workspace
                            .ok_or_else(|| de::Error::missing_field("workspace"))?,
                    }),
                    KindTag::Unknown => Ok(PlacementMessage::Unknown),
                }
            }
        }

        deserializer.deserialize_map(MessageVisitor)
    }
}

impl PlacementMessage {
    pub fn set(workspace: impl Into<String>, placement: Placement) -> Self {
        Self::Set { v: PLACEMENT_MESSAGE_VERSION, workspace: workspace.into(), placement }
    }

    pub fn moved(
        workspace: impl Into<String>,
        placement: Placement,
        from_generation: Option<u64>,
    ) -> Self {
        Self::Moved {
            v: PLACEMENT_MESSAGE_VERSION,
            workspace: workspace.into(),
            placement,
            from_generation,
        }
    }

    pub fn removed(workspace: impl Into<String>) -> Self {
        Self::Removed { v: PLACEMENT_MESSAGE_VERSION, workspace: workspace.into() }
    }

    /// The workspace the message is about (none for [`PlacementMessage::Unknown`]).
    pub fn workspace(&self) -> Option<&str> {
        match self {
            Self::Set { workspace, .. }
            | Self::Moved { workspace, .. }
            | Self::Removed { workspace, .. } => Some(workspace),
            Self::Unknown => None,
        }
    }
}

/// What applying one [`PlacementMessage`] did, as the daemon answers it. Same lockstep rules:
/// `v`, unknown fields ignored, every later field defaulted, an unknown `result` read as
/// [`PlacementResult::Unknown`].
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PlacementReply {
    #[serde(default = "version")]
    pub v: u32,
    pub result: PlacementResult,
    /// The workspace's generation after a set or move.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub generation: Option<u64>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum PlacementResult {
    Placed,
    Removed,
    Ignored,
    #[serde(other)]
    Unknown,
}

impl From<&Applied> for PlacementReply {
    fn from(applied: &Applied) -> Self {
        let (result, generation) = match applied {
            Applied::Placed { generation } => (PlacementResult::Placed, Some(*generation)),
            Applied::Removed => (PlacementResult::Removed, None),
            Applied::Ignored => (PlacementResult::Ignored, None),
        };
        Self { v: PLACEMENT_MESSAGE_VERSION, result, generation }
    }
}

#[cfg(test)]
#[path = "messages_tests.rs"]
mod tests;
