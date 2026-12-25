//! Runtime discovery for the workspace RPC.
//!
//! The manifest is generated from the same Rust wire enums that encode requests and
//! responses. A client can therefore discover the methods, strict request shapes and
//! response shapes served by this daemon without comparing build versions.

#[cfg(feature = "schema")]
use std::sync::OnceLock;

#[cfg(feature = "schema")]
use schemars::{JsonSchema, generate::SchemaSettings};
use serde::{Deserialize, Serialize};
use serde_json::Value;
#[cfg(feature = "schema")]
use serde_json::json;

use crate::rpc::RemoteCapability;
#[cfg(feature = "schema")]
use crate::rpc::{WorkspaceRequest, WorkspaceResponse};

pub const CONTRACT: &str = "cmux-remote-workspace";
pub const CONTRACT_VERSION: u32 = 1;
pub const DISCOVERY_CAPABILITY: &str = "api-describe-v1";

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "schema", derive(JsonSchema))]
pub struct WorkspaceApiMethod {
    pub name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub capability: Option<String>,
    /// The complete tagged request schema for this method.
    pub request: Value,
    /// The complete tagged response schema for this method.
    pub response: Value,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "schema", derive(JsonSchema))]
pub struct WorkspaceApiManifest {
    pub contract: String,
    pub version: u32,
    /// Stable digest of contract, version, methods and their schemas.
    pub digest: String,
    pub methods: Vec<WorkspaceApiMethod>,
}

#[cfg(feature = "schema")]
struct MethodSpec {
    name: &'static str,
    response_tags: &'static [&'static str],
    capability: Option<&'static str>,
}

#[cfg(feature = "schema")]
const METHODS: &[MethodSpec] = &[
    MethodSpec { name: "capabilities", response_tags: &["capabilities"], capability: None },
    MethodSpec {
        name: "open-workspace",
        response_tags: &["workspace"],
        capability: Some("workspace-files-v1"),
    },
    MethodSpec {
        name: "list-workspaces",
        response_tags: &["workspaces"],
        capability: Some("workspace-files-v1"),
    },
    MethodSpec { name: "stat", response_tags: &["stat"], capability: Some("workspace-files-v1") },
    MethodSpec {
        name: "read-file",
        response_tags: &["file"],
        capability: Some("workspace-files-v1"),
    },
    MethodSpec {
        name: "write-file",
        response_tags: &["written"],
        capability: Some("workspace-files-v1"),
    },
    MethodSpec {
        name: "list-directory",
        response_tags: &["directory"],
        capability: Some("workspace-files-v1"),
    },
    MethodSpec {
        name: "search",
        response_tags: &["search"],
        capability: Some("workspace-search-v1"),
    },
    MethodSpec {
        name: "apply-patch",
        response_tags: &["patch"],
        capability: Some("workspace-patch-v1"),
    },
    MethodSpec {
        name: "git-status",
        response_tags: &["git-status"],
        capability: Some("workspace-files-v1"),
    },
    MethodSpec {
        name: "diff",
        response_tags: &["diff", "structured-diff"],
        capability: Some("workspace-diff-v1"),
    },
    MethodSpec {
        name: "spawn-process",
        response_tags: &["process-started"],
        capability: Some("process-pipes-v1"),
    },
    MethodSpec {
        name: "spawn-process-with-handle",
        response_tags: &["process-started"],
        capability: Some("process-handles-v2"),
    },
    MethodSpec {
        name: "write-process",
        response_tags: &["process-write-accepted"],
        capability: Some("process-pipes-v1"),
    },
    MethodSpec {
        name: "resize-process",
        response_tags: &["process-resized"],
        capability: Some("process-pty-v1"),
    },
    MethodSpec {
        name: "signal-process",
        response_tags: &["process-signaled"],
        capability: Some("process-pipes-v1"),
    },
    MethodSpec {
        name: "wait-process",
        response_tags: &["process-exit"],
        capability: Some("process-pipes-v1"),
    },
    MethodSpec {
        name: "read-process-events",
        response_tags: &["process-events", "process-replay-gap"],
        capability: Some("process-replay-v1"),
    },
    MethodSpec {
        name: "list-processes",
        response_tags: &["processes"],
        capability: Some("process-catalog-v1"),
    },
    MethodSpec {
        name: "snapshot-process-terminal",
        response_tags: &["process-terminal-snapshot"],
        capability: Some("process-terminal-snapshot-v1"),
    },
    MethodSpec {
        name: "finish-operation",
        response_tags: &["operation-finished"],
        capability: Some("process-lifecycle-v2"),
    },
    MethodSpec {
        name: "close-workspace",
        response_tags: &["workspace-closed"],
        capability: Some("process-lifecycle-v2"),
    },
    MethodSpec {
        name: "cancel-request",
        response_tags: &["request-canceled"],
        capability: Some("request-control-v1"),
    },
    MethodSpec {
        name: "create-route",
        response_tags: &["route-created"],
        capability: Some("tcp-routes-v1"),
    },
    MethodSpec {
        name: "close-route",
        response_tags: &["closed"],
        capability: Some("tcp-routes-v1"),
    },
    MethodSpec {
        name: "computer-use-capabilities",
        response_tags: &["computer-use-capabilities"],
        capability: Some("computer-use-negotiation-v1"),
    },
    MethodSpec {
        name: "computer-use-capabilities-v1",
        response_tags: &["computer-use-capabilities-v1"],
        capability: Some("computer-use-v1"),
    },
    MethodSpec {
        name: "invoke-computer-use",
        response_tags: &["computer-use-accepted"],
        capability: Some("computer-use-v1"),
    },
    MethodSpec {
        name: "cancel-computer-use",
        response_tags: &["computer-use-canceled"],
        capability: Some("computer-use-v1"),
    },
    MethodSpec {
        name: "replace-machine-secrets",
        response_tags: &["machine-secrets-replaced"],
        capability: Some("secrets-v1"),
    },
    MethodSpec {
        name: "replace-git-host-token",
        response_tags: &["git-host-token-replaced"],
        capability: Some("git-host-tokens-v1"),
    },
    MethodSpec {
        name: "api-list",
        response_tags: &["api-list"],
        capability: Some(DISCOVERY_CAPABILITY),
    },
    MethodSpec {
        name: "api-describe",
        response_tags: &["api-description"],
        capability: Some(DISCOVERY_CAPABILITY),
    },
    MethodSpec {
        name: "api-llms",
        response_tags: &["api-llms"],
        capability: Some(DISCOVERY_CAPABILITY),
    },
];

#[cfg(feature = "schema")]
fn schema<T: JsonSchema>() -> Value {
    SchemaSettings::draft2020_12()
        .for_serialize()
        .into_generator()
        .into_root_schema_for::<T>()
        .to_value()
}

#[cfg(feature = "schema")]
fn variant_schema(root: &Value, tag: &str) -> Value {
    let variants = root.get("oneOf").or_else(|| root.get("anyOf")).and_then(Value::as_array);
    let Some(variant) = variants.and_then(|variants| {
        variants.iter().find(|variant| {
            variant
                .pointer("/properties/type/const")
                .and_then(Value::as_str)
                .or_else(|| variant.pointer("/properties/type/enum/0").and_then(Value::as_str))
                == Some(tag)
        })
    }) else {
        return root.clone();
    };
    let mut schema = variant.clone();
    if let (Some(definitions), Some(object)) = (root.get("$defs"), schema.as_object_mut()) {
        object.insert("$defs".to_owned(), definitions.clone());
    }
    schema
}

#[cfg(feature = "schema")]
fn response_schema(root: &Value, tags: &[&str]) -> Value {
    if let [tag] = tags {
        return variant_schema(root, tag);
    }
    let variants = tags.iter().map(|tag| variant_schema(root, tag)).collect::<Vec<_>>();
    json!({ "oneOf": variants })
}

#[cfg(feature = "schema")]
fn build_manifest() -> WorkspaceApiManifest {
    let request = schema::<WorkspaceRequest>();
    let response = schema::<WorkspaceResponse>();
    let methods = METHODS
        .iter()
        .map(|spec| WorkspaceApiMethod {
            name: spec.name.to_owned(),
            capability: spec.capability.map(str::to_owned),
            request: variant_schema(&request, spec.name),
            response: response_schema(&response, spec.response_tags),
        })
        .collect::<Vec<_>>();
    let canonical = serde_json::to_string(&json!({
        "contract": CONTRACT,
        "version": CONTRACT_VERSION,
        "methods": methods,
    }))
    .unwrap_or_default();
    let digest = format!("fnv1a64:{:016x}", fnv1a64(canonical.as_bytes()));
    WorkspaceApiManifest {
        contract: CONTRACT.to_owned(),
        version: CONTRACT_VERSION,
        digest,
        methods,
    }
}

#[cfg(feature = "schema")]
pub fn manifest() -> &'static WorkspaceApiManifest {
    static MANIFEST: OnceLock<WorkspaceApiManifest> = OnceLock::new();
    MANIFEST.get_or_init(build_manifest)
}

#[cfg(feature = "schema")]
pub fn describe(method: &str) -> Option<&'static WorkspaceApiMethod> {
    manifest().methods.iter().find(|entry| entry.name == method)
}

pub fn capability(name: &str) -> Option<RemoteCapability> {
    Some(match name {
        DISCOVERY_CAPABILITY => RemoteCapability::ApiDescribeV1,
        "workspace-files-v1" => RemoteCapability::WorkspaceFilesV1,
        "workspace-search-v1" => RemoteCapability::WorkspaceSearchV1,
        "workspace-patch-v1" => RemoteCapability::WorkspacePatchV1,
        "workspace-diff-v1" => RemoteCapability::WorkspaceDiffV1,
        "process-pipes-v1" => RemoteCapability::ProcessPipesV1,
        "process-handles-v2" => RemoteCapability::ProcessHandlesV2,
        "process-pty-v1" => RemoteCapability::ProcessPtyV1,
        "process-replay-v1" => RemoteCapability::ProcessReplayV1,
        "process-catalog-v1" => RemoteCapability::ProcessCatalogV1,
        "process-terminal-snapshot-v1" => RemoteCapability::ProcessTerminalSnapshotV1,
        "process-lifecycle-v2" => RemoteCapability::ProcessLifecycleV2,
        "request-control-v1" => RemoteCapability::RequestControlV1,
        "tcp-routes-v1" => RemoteCapability::TcpRoutesV1,
        "computer-use-negotiation-v1" => RemoteCapability::ComputerUseNegotiationV1,
        "computer-use-v1" => RemoteCapability::ComputerUseV1,
        "secrets-v1" => RemoteCapability::SecretsV1,
        "git-host-tokens-v1" => RemoteCapability::GitHostTokensV1,
        _ => return None,
    })
}

#[cfg(feature = "schema")]
pub fn llms_txt() -> String {
    let mut text = String::from(
        "# cmux remote workspace API\n\n\
         Every method is served by the authenticated workspace RPC. Request fields are strict.\n\
         Readers may ignore response fields and event kinds they do not know.\n\n",
    );
    for method in &manifest().methods {
        text.push_str("- ");
        text.push_str(&method.name);
        if let Some(capability) = &method.capability {
            text.push_str(" capability ");
            text.push_str(capability);
        }
        text.push('\n');
    }
    text
}

#[cfg(feature = "schema")]
fn fnv1a64(bytes: &[u8]) -> u64 {
    let mut hash = 0xcbf29ce484222325;
    for byte in bytes {
        hash ^= u64::from(*byte);
        hash = hash.wrapping_mul(0x100000001b3);
    }
    hash
}

#[cfg(all(test, feature = "schema"))]
mod tests {
    use super::*;

    #[test]
    fn manifest_has_strict_schemas_for_every_method() {
        let manifest = manifest();
        assert_eq!(manifest.contract, CONTRACT);
        assert_eq!(manifest.methods.len(), METHODS.len());
        assert!(manifest.digest.starts_with("fnv1a64:"));
        for method in &manifest.methods {
            assert_eq!(method.request["additionalProperties"], false, "{} request", method.name);
            assert!(
                method.request["properties"]["type"].is_object(),
                "{} request tag",
                method.name
            );
            assert!(method.response.is_object(), "{} response", method.name);
        }
    }

    #[test]
    fn llms_lists_discoverable_methods() {
        let text = llms_txt();
        assert!(text.contains("# cmux remote workspace API"));
        assert!(text.contains("- api-describe capability api-describe-v1"));
    }
}
