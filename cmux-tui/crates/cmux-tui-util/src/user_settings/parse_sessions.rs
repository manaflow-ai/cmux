use std::fmt;

use serde::de::{self, Deserialize, Deserializer, IgnoredAny, MapAccess, SeqAccess, Visitor};

use super::parse_common::BorrowedKey;
use super::*;

#[derive(Default)]
struct PlacementField(NewWorkspacePlacement);

impl<'de> Deserialize<'de> for PlacementField {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = PlacementField;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("any JSON value")
            }
            fn visit_str<E: de::Error>(self, s: &str) -> Result<PlacementField, E> {
                Ok(PlacementField(match s {
                    "top" => NewWorkspacePlacement::Top,
                    "afterCurrent" => NewWorkspacePlacement::AfterCurrent,
                    "bottom" => NewWorkspacePlacement::Bottom,
                    _ => NewWorkspacePlacement::default(),
                }))
            }
            fn visit_bool<E: de::Error>(self, _: bool) -> Result<PlacementField, E> {
                Ok(PlacementField::default())
            }
            fn visit_i64<E: de::Error>(self, _: i64) -> Result<PlacementField, E> {
                Ok(PlacementField::default())
            }
            fn visit_u64<E: de::Error>(self, _: u64) -> Result<PlacementField, E> {
                Ok(PlacementField::default())
            }
            fn visit_f64<E: de::Error>(self, _: f64) -> Result<PlacementField, E> {
                Ok(PlacementField::default())
            }
            fn visit_unit<E: de::Error>(self) -> Result<PlacementField, E> {
                Ok(PlacementField::default())
            }
            fn visit_none<E: de::Error>(self) -> Result<PlacementField, E> {
                Ok(PlacementField::default())
            }
            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<PlacementField, A::Error> {
                while seq.next_element::<IgnoredAny>()?.is_some() {}
                Ok(PlacementField::default())
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<PlacementField, A::Error> {
                while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
                Ok(PlacementField::default())
            }
        }
        deserializer.deserialize_any(V)
    }
}

#[derive(Default)]
pub(super) struct WorkspacesSection {
    pub(super) new_placement: NewWorkspacePlacement,
}

impl<'de> Deserialize<'de> for WorkspacesSection {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = WorkspacesSection;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("workspaces object")
            }
            ignore_non_map!();
            fn visit_map<A: MapAccess<'de>>(
                self,
                mut map: A,
            ) -> Result<WorkspacesSection, A::Error> {
                let mut out = WorkspacesSection::default();
                while let Some(key) = map.next_key::<BorrowedKey<'de>>()? {
                    if key.0.as_ref() == "newPlacement" {
                        out.new_placement = map.next_value::<PlacementField>()?.0;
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
pub(super) struct PlacementDoc {
    pub(super) placement: NewWorkspacePlacement,
}

impl<'de> Deserialize<'de> for PlacementDoc {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = PlacementDoc;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("settings object")
            }
            ignore_non_map!();
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<PlacementDoc, A::Error> {
                let mut out = PlacementDoc::default();
                while let Some(key) = map.next_key::<BorrowedKey<'de>>()? {
                    if key.0.as_ref() == "workspaces" {
                        out.placement = map.next_value::<WorkspacesSection>()?.new_placement;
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
pub(super) struct ResumeAgentsSection {
    pub(super) resume_agents: OptBool,
}

impl<'de> Deserialize<'de> for ResumeAgentsSection {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = ResumeAgentsSection;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("sessions object")
            }
            ignore_non_map!();
            fn visit_map<A: MapAccess<'de>>(
                self,
                mut map: A,
            ) -> Result<ResumeAgentsSection, A::Error> {
                let mut out = ResumeAgentsSection::default();
                while let Some(key) = map.next_key::<BorrowedKey<'de>>()? {
                    if key.0.as_ref() == "resumeAgents" {
                        out.resume_agents = map.next_value()?;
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
pub(super) struct ResumeAgentsDoc {
    pub(super) resume_agents: OptBool,
}

impl<'de> Deserialize<'de> for ResumeAgentsDoc {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = ResumeAgentsDoc;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("settings object")
            }
            ignore_non_map!();
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<ResumeAgentsDoc, A::Error> {
                let mut out = ResumeAgentsDoc::default();
                while let Some(key) = map.next_key::<BorrowedKey<'de>>()? {
                    if key.0.as_ref() == "sessions" {
                        out.resume_agents = map.next_value::<ResumeAgentsSection>()?.resume_agents;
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
pub(super) struct SessionsAskSection {
    pub(super) ask: OptBool,
    pub(super) never: Option<Value>,
}

impl<'de> Deserialize<'de> for SessionsAskSection {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = SessionsAskSection;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("sessions object")
            }
            ignore_non_map!();
            fn visit_map<A: MapAccess<'de>>(
                self,
                mut map: A,
            ) -> Result<SessionsAskSection, A::Error> {
                let mut out = SessionsAskSection::default();
                while let Some(key) = map.next_key::<BorrowedKey<'de>>()? {
                    match key.0.as_ref() {
                        "askAgentResume" => out.ask = map.next_value()?,
                        "agentResumeNeverAsk" => out.never = Some(map.next_value()?),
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
pub(super) struct AgentResumeAskDoc {
    pub(super) flat_ask: OptBool,
    pub(super) nested_ask: OptBool,
    pub(super) flat_never: Option<Value>,
    pub(super) nested_never: Option<Value>,
}

impl<'de> Deserialize<'de> for AgentResumeAskDoc {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = AgentResumeAskDoc;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("settings object")
            }
            ignore_non_map!();
            fn visit_map<A: MapAccess<'de>>(
                self,
                mut map: A,
            ) -> Result<AgentResumeAskDoc, A::Error> {
                let mut out = AgentResumeAskDoc::default();
                while let Some(key) = map.next_key::<BorrowedKey<'de>>()? {
                    match key.0.as_ref() {
                        AGENT_RESUME_ASK_KEY => out.flat_ask = map.next_value()?,
                        AGENT_RESUME_NEVER_KEY => out.flat_never = Some(map.next_value()?),
                        "sessions" => {
                            let sec = map.next_value::<SessionsAskSection>()?;
                            out.nested_ask = sec.ask;
                            out.nested_never = sec.never;
                        }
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
