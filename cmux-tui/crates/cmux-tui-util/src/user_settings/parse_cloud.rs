use std::fmt;

use serde::de::{self, Deserialize, Deserializer, IgnoredAny, MapAccess, SeqAccess, Visitor};

use super::parse_common::BorrowedKey;
use super::*;

#[derive(Default)]
pub(super) struct AutoCloudSection {
    pub(super) auto_cloud: OptBool,
}

impl<'de> Deserialize<'de> for AutoCloudSection {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = AutoCloudSection;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("section object")
            }
            ignore_non_map!();
            fn visit_map<A: MapAccess<'de>>(
                self,
                mut map: A,
            ) -> Result<AutoCloudSection, A::Error> {
                let mut out = AutoCloudSection::default();
                while let Some(key) = map.next_key::<BorrowedKey<'de>>()? {
                    if key.0.as_ref() == "autoCloud" {
                        out.auto_cloud = map.next_value()?;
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
pub(super) struct LabsAutoCloudDoc {
    pub(super) flat: OptBool,
    pub(super) nested: OptBool,
}

impl<'de> Deserialize<'de> for LabsAutoCloudDoc {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = LabsAutoCloudDoc;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("settings object")
            }
            ignore_non_map!();
            fn visit_map<A: MapAccess<'de>>(
                self,
                mut map: A,
            ) -> Result<LabsAutoCloudDoc, A::Error> {
                let mut out = LabsAutoCloudDoc::default();
                while let Some(key) = map.next_key::<BorrowedKey<'de>>()? {
                    match key.0.as_ref() {
                        LABS_AUTO_CLOUD_KEY => out.flat = map.next_value()?,
                        "labs" => out.nested = map.next_value::<AutoCloudSection>()?.auto_cloud,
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
pub(super) struct CloudAutoCloudDoc {
    pub(super) flat: OptBool,
    pub(super) nested: OptBool,
}

impl<'de> Deserialize<'de> for CloudAutoCloudDoc {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = CloudAutoCloudDoc;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("settings object")
            }
            ignore_non_map!();
            fn visit_map<A: MapAccess<'de>>(
                self,
                mut map: A,
            ) -> Result<CloudAutoCloudDoc, A::Error> {
                let mut out = CloudAutoCloudDoc::default();
                while let Some(key) = map.next_key::<BorrowedKey<'de>>()? {
                    match key.0.as_ref() {
                        AUTO_CLOUD_KEY => out.flat = map.next_value()?,
                        "cloud" => out.nested = map.next_value::<AutoCloudSection>()?.auto_cloud,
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
pub(super) struct AgentsMcpSection {
    pub(super) cmux_mcp: Option<Value>,
    pub(super) claude: OptBool,
    pub(super) codex: OptBool,
}

impl<'de> Deserialize<'de> for AgentsMcpSection {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = AgentsMcpSection;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("agents object")
            }
            ignore_non_map!();
            fn visit_map<A: MapAccess<'de>>(
                self,
                mut map: A,
            ) -> Result<AgentsMcpSection, A::Error> {
                let mut out = AgentsMcpSection::default();
                while let Some(key) = map.next_key::<BorrowedKey<'de>>()? {
                    match key.0.as_ref() {
                        "cmuxMcp" => out.cmux_mcp = Some(map.next_value()?),
                        "cmuxMcpClaude" => out.claude = map.next_value()?,
                        "cmuxMcpCodex" => out.codex = map.next_value()?,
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
pub(super) struct AgentsMcpDoc {
    pub(super) flat_mcp: Option<Value>,
    pub(super) nested_mcp: Option<Value>,
    pub(super) flat_claude: OptBool,
    pub(super) nested_claude: OptBool,
    pub(super) flat_codex: OptBool,
    pub(super) nested_codex: OptBool,
}

impl<'de> Deserialize<'de> for AgentsMcpDoc {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = AgentsMcpDoc;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("settings object")
            }
            ignore_non_map!();
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<AgentsMcpDoc, A::Error> {
                let mut out = AgentsMcpDoc::default();
                while let Some(key) = map.next_key::<BorrowedKey<'de>>()? {
                    match key.0.as_ref() {
                        AgentsCmuxMcp::KEY => out.flat_mcp = Some(map.next_value()?),
                        "agents.cmuxMcpClaude" => out.flat_claude = map.next_value()?,
                        "agents.cmuxMcpCodex" => out.flat_codex = map.next_value()?,
                        "agents" => {
                            let sec = map.next_value::<AgentsMcpSection>()?;
                            out.nested_mcp = sec.cmux_mcp;
                            out.nested_claude = sec.claude;
                            out.nested_codex = sec.codex;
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

impl AgentsMcpDoc {
    pub(super) fn mcp_file_value(self) -> Option<Value> {
        if self.flat_mcp.as_ref().and_then(Value::as_str) == Some("off") {
            return self.flat_mcp;
        }
        if self.nested_mcp.as_ref().and_then(Value::as_str) == Some("off") {
            return self.nested_mcp;
        }
        self.flat_mcp.or(self.nested_mcp)
    }
}
