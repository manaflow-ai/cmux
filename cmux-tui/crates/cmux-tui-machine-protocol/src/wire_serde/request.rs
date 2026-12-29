use std::fmt;

use serde::de::{self, Deserializer, Error as _, IgnoredAny, MapAccess, Visitor};
use serde::ser::SerializeMap as _;
use serde::{Deserialize, Serialize, Serializer};

use super::buffered::{BufferedError, BufferedValue};
use crate::{
    AcknowledgeNoticeParams, CloseMachineParams, ConnectExternalMachineParams, CreateMachineParams,
    CreateWorkspaceParams, HelloParams, InvokeActionParams, LaneVmCreateParams, LaneVmMoveParams,
    LaneVmResumeParams, LaneVmSuspendParams, MachineLifecycleSnapshotParams, MachineMutationParams,
    NegotiateClientCapabilitiesParams, OpaqueId, OpenMachineParams, Protocol, ProviderRequest,
    RenameMachineParams, RenameWorkspaceParams, RequestEnvelope, SelectScopeParams, SnapshotParams,
    SubscribeNoticesParams, Version, WorkspaceMutationParams, WorkspaceSnapshotParams,
};

#[derive(Clone, Copy)]
enum MethodTag {
    Hello,
    NegotiateClientCapabilities,
    SubscribeNotices,
    AcknowledgeNotice,
    Snapshot,
    OpenMachine,
    SelectScope,
    CreateMachine,
    ConnectExternalMachine,
    MachineLifecycleSnapshot,
    RenameMachine,
    DeleteMachine,
    RestoreMachine,
    PurgeMachine,
    CreateWorkspace,
    WorkspaceSnapshot,
    RenameWorkspace,
    DeleteWorkspace,
    RestoreWorkspace,
    PurgeWorkspace,
    InvokeAction,
    CloseMachine,
    LaneVmCreate,
    LaneVmSuspend,
    LaneVmResume,
    LaneVmMove,
    LaneVmDelete,
}

impl MethodTag {
    fn from_str(value: &str) -> Option<Self> {
        Some(match value {
            "hello" => Self::Hello,
            "negotiate_client_capabilities" => Self::NegotiateClientCapabilities,
            "subscribe_notices" => Self::SubscribeNotices,
            "acknowledge_notice" => Self::AcknowledgeNotice,
            "snapshot" => Self::Snapshot,
            "open_machine" => Self::OpenMachine,
            "select_scope" => Self::SelectScope,
            "create_machine" => Self::CreateMachine,
            "connect_external_machine" => Self::ConnectExternalMachine,
            "machine_lifecycle_snapshot" => Self::MachineLifecycleSnapshot,
            "rename_machine" => Self::RenameMachine,
            "delete_machine" => Self::DeleteMachine,
            "restore_machine" => Self::RestoreMachine,
            "purge_machine" => Self::PurgeMachine,
            "create_workspace" => Self::CreateWorkspace,
            "workspace_snapshot" => Self::WorkspaceSnapshot,
            "rename_workspace" => Self::RenameWorkspace,
            "delete_workspace" => Self::DeleteWorkspace,
            "restore_workspace" => Self::RestoreWorkspace,
            "purge_workspace" => Self::PurgeWorkspace,
            "invoke_action" => Self::InvokeAction,
            "close_machine" => Self::CloseMachine,
            "lane_vm_create" => Self::LaneVmCreate,
            "lane_vm_suspend" => Self::LaneVmSuspend,
            "lane_vm_resume" => Self::LaneVmResume,
            "lane_vm_move" => Self::LaneVmMove,
            "lane_vm_delete" => Self::LaneVmDelete,
            _ => return None,
        })
    }
}

impl<'de> Deserialize<'de> for MethodTag {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct MethodTagVisitor;
        impl Visitor<'_> for MethodTagVisitor {
            type Value = MethodTag;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("provider request method name")
            }
            fn visit_str<E: de::Error>(self, value: &str) -> Result<Self::Value, E> {
                MethodTag::from_str(value)
                    .ok_or_else(|| E::custom(format!("unknown provider method `{value}`")))
            }
        }
        deserializer.deserialize_str(MethodTagVisitor)
    }
}

fn serialize_request_entries<M: serde::ser::SerializeMap>(
    map: &mut M,
    request: &ProviderRequest,
) -> Result<(), M::Error> {
    match request {
        ProviderRequest::Hello(p) => {
            map.serialize_entry("method", "hello")?;
            map.serialize_entry("params", p)
        }
        ProviderRequest::NegotiateClientCapabilities(p) => {
            map.serialize_entry("method", "negotiate_client_capabilities")?;
            map.serialize_entry("params", p)
        }
        ProviderRequest::SubscribeNotices(p) => {
            map.serialize_entry("method", "subscribe_notices")?;
            map.serialize_entry("params", p)
        }
        ProviderRequest::AcknowledgeNotice(p) => {
            map.serialize_entry("method", "acknowledge_notice")?;
            map.serialize_entry("params", p)
        }
        ProviderRequest::Snapshot(p) => {
            map.serialize_entry("method", "snapshot")?;
            map.serialize_entry("params", p)
        }
        ProviderRequest::OpenMachine(p) => {
            map.serialize_entry("method", "open_machine")?;
            map.serialize_entry("params", p)
        }
        ProviderRequest::SelectScope(p) => {
            map.serialize_entry("method", "select_scope")?;
            map.serialize_entry("params", p)
        }
        ProviderRequest::CreateMachine(p) => {
            map.serialize_entry("method", "create_machine")?;
            map.serialize_entry("params", p)
        }
        ProviderRequest::ConnectExternalMachine(p) => {
            map.serialize_entry("method", "connect_external_machine")?;
            map.serialize_entry("params", p)
        }
        ProviderRequest::MachineLifecycleSnapshot(p) => {
            map.serialize_entry("method", "machine_lifecycle_snapshot")?;
            map.serialize_entry("params", p)
        }
        ProviderRequest::RenameMachine(p) => {
            map.serialize_entry("method", "rename_machine")?;
            map.serialize_entry("params", p)
        }
        ProviderRequest::DeleteMachine(p) => {
            map.serialize_entry("method", "delete_machine")?;
            map.serialize_entry("params", p)
        }
        ProviderRequest::RestoreMachine(p) => {
            map.serialize_entry("method", "restore_machine")?;
            map.serialize_entry("params", p)
        }
        ProviderRequest::PurgeMachine(p) => {
            map.serialize_entry("method", "purge_machine")?;
            map.serialize_entry("params", p)
        }
        ProviderRequest::CreateWorkspace(p) => {
            map.serialize_entry("method", "create_workspace")?;
            map.serialize_entry("params", p)
        }
        ProviderRequest::WorkspaceSnapshot(p) => {
            map.serialize_entry("method", "workspace_snapshot")?;
            map.serialize_entry("params", p)
        }
        ProviderRequest::RenameWorkspace(p) => {
            map.serialize_entry("method", "rename_workspace")?;
            map.serialize_entry("params", p)
        }
        ProviderRequest::DeleteWorkspace(p) => {
            map.serialize_entry("method", "delete_workspace")?;
            map.serialize_entry("params", p)
        }
        ProviderRequest::RestoreWorkspace(p) => {
            map.serialize_entry("method", "restore_workspace")?;
            map.serialize_entry("params", p)
        }
        ProviderRequest::PurgeWorkspace(p) => {
            map.serialize_entry("method", "purge_workspace")?;
            map.serialize_entry("params", p)
        }
        ProviderRequest::InvokeAction(p) => {
            map.serialize_entry("method", "invoke_action")?;
            map.serialize_entry("params", p)
        }
        ProviderRequest::CloseMachine(p) => {
            map.serialize_entry("method", "close_machine")?;
            map.serialize_entry("params", p)
        }
        ProviderRequest::LaneVmCreate(p) => {
            map.serialize_entry("method", "lane_vm_create")?;
            map.serialize_entry("params", p)
        }
        ProviderRequest::LaneVmSuspend(p) => {
            map.serialize_entry("method", "lane_vm_suspend")?;
            map.serialize_entry("params", p)
        }
        ProviderRequest::LaneVmResume(p) => {
            map.serialize_entry("method", "lane_vm_resume")?;
            map.serialize_entry("params", p)
        }
        ProviderRequest::LaneVmMove(p) => {
            map.serialize_entry("method", "lane_vm_move")?;
            map.serialize_entry("params", p)
        }
        ProviderRequest::LaneVmDelete(p) => {
            map.serialize_entry("method", "lane_vm_delete")?;
            map.serialize_entry("params", p)
        }
    }
}

fn decode_request_params_from_map<'de, A: MapAccess<'de>>(
    method: MethodTag,
    map: &mut A,
) -> Result<ProviderRequest, A::Error> {
    Ok(match method {
        MethodTag::Hello => ProviderRequest::Hello(map.next_value::<HelloParams>()?),
        MethodTag::NegotiateClientCapabilities => ProviderRequest::NegotiateClientCapabilities(
            map.next_value::<NegotiateClientCapabilitiesParams>()?,
        ),
        MethodTag::SubscribeNotices => {
            ProviderRequest::SubscribeNotices(map.next_value::<SubscribeNoticesParams>()?)
        }
        MethodTag::AcknowledgeNotice => {
            ProviderRequest::AcknowledgeNotice(map.next_value::<AcknowledgeNoticeParams>()?)
        }
        MethodTag::Snapshot => ProviderRequest::Snapshot(map.next_value::<SnapshotParams>()?),
        MethodTag::OpenMachine => {
            ProviderRequest::OpenMachine(map.next_value::<OpenMachineParams>()?)
        }
        MethodTag::SelectScope => {
            ProviderRequest::SelectScope(map.next_value::<SelectScopeParams>()?)
        }
        MethodTag::CreateMachine => {
            ProviderRequest::CreateMachine(map.next_value::<CreateMachineParams>()?)
        }
        MethodTag::ConnectExternalMachine => ProviderRequest::ConnectExternalMachine(
            map.next_value::<ConnectExternalMachineParams>()?,
        ),
        MethodTag::MachineLifecycleSnapshot => ProviderRequest::MachineLifecycleSnapshot(
            map.next_value::<MachineLifecycleSnapshotParams>()?,
        ),
        MethodTag::RenameMachine => {
            ProviderRequest::RenameMachine(map.next_value::<RenameMachineParams>()?)
        }
        MethodTag::DeleteMachine => {
            ProviderRequest::DeleteMachine(map.next_value::<MachineMutationParams>()?)
        }
        MethodTag::RestoreMachine => {
            ProviderRequest::RestoreMachine(map.next_value::<MachineMutationParams>()?)
        }
        MethodTag::PurgeMachine => {
            ProviderRequest::PurgeMachine(map.next_value::<MachineMutationParams>()?)
        }
        MethodTag::CreateWorkspace => {
            ProviderRequest::CreateWorkspace(map.next_value::<CreateWorkspaceParams>()?)
        }
        MethodTag::WorkspaceSnapshot => {
            ProviderRequest::WorkspaceSnapshot(map.next_value::<WorkspaceSnapshotParams>()?)
        }
        MethodTag::RenameWorkspace => {
            ProviderRequest::RenameWorkspace(map.next_value::<RenameWorkspaceParams>()?)
        }
        MethodTag::DeleteWorkspace => {
            ProviderRequest::DeleteWorkspace(map.next_value::<WorkspaceMutationParams>()?)
        }
        MethodTag::RestoreWorkspace => {
            ProviderRequest::RestoreWorkspace(map.next_value::<WorkspaceMutationParams>()?)
        }
        MethodTag::PurgeWorkspace => {
            ProviderRequest::PurgeWorkspace(map.next_value::<WorkspaceMutationParams>()?)
        }
        MethodTag::InvokeAction => {
            ProviderRequest::InvokeAction(map.next_value::<InvokeActionParams>()?)
        }
        MethodTag::CloseMachine => {
            ProviderRequest::CloseMachine(map.next_value::<CloseMachineParams>()?)
        }
        MethodTag::LaneVmCreate => {
            ProviderRequest::LaneVmCreate(map.next_value::<LaneVmCreateParams>()?)
        }
        MethodTag::LaneVmSuspend => {
            ProviderRequest::LaneVmSuspend(map.next_value::<LaneVmSuspendParams>()?)
        }
        MethodTag::LaneVmResume => {
            ProviderRequest::LaneVmResume(map.next_value::<LaneVmResumeParams>()?)
        }
        MethodTag::LaneVmMove => ProviderRequest::LaneVmMove(map.next_value::<LaneVmMoveParams>()?),
        MethodTag::LaneVmDelete => {
            ProviderRequest::LaneVmDelete(map.next_value::<MachineMutationParams>()?)
        }
    })
}

fn decode_request_params_buffered<E: de::Error>(
    method: MethodTag,
    params: BufferedValue,
) -> Result<ProviderRequest, E> {
    let map_err = |err: BufferedError| E::custom(err.0);
    Ok(match method {
        MethodTag::Hello => {
            ProviderRequest::Hello(HelloParams::deserialize(params).map_err(map_err)?)
        }
        MethodTag::NegotiateClientCapabilities => ProviderRequest::NegotiateClientCapabilities(
            NegotiateClientCapabilitiesParams::deserialize(params).map_err(map_err)?,
        ),
        MethodTag::SubscribeNotices => ProviderRequest::SubscribeNotices(
            SubscribeNoticesParams::deserialize(params).map_err(map_err)?,
        ),
        MethodTag::AcknowledgeNotice => ProviderRequest::AcknowledgeNotice(
            AcknowledgeNoticeParams::deserialize(params).map_err(map_err)?,
        ),
        MethodTag::Snapshot => {
            ProviderRequest::Snapshot(SnapshotParams::deserialize(params).map_err(map_err)?)
        }
        MethodTag::OpenMachine => {
            ProviderRequest::OpenMachine(OpenMachineParams::deserialize(params).map_err(map_err)?)
        }
        MethodTag::SelectScope => {
            ProviderRequest::SelectScope(SelectScopeParams::deserialize(params).map_err(map_err)?)
        }
        MethodTag::CreateMachine => ProviderRequest::CreateMachine(
            CreateMachineParams::deserialize(params).map_err(map_err)?,
        ),
        MethodTag::ConnectExternalMachine => ProviderRequest::ConnectExternalMachine(
            ConnectExternalMachineParams::deserialize(params).map_err(map_err)?,
        ),
        MethodTag::MachineLifecycleSnapshot => ProviderRequest::MachineLifecycleSnapshot(
            MachineLifecycleSnapshotParams::deserialize(params).map_err(map_err)?,
        ),
        MethodTag::RenameMachine => ProviderRequest::RenameMachine(
            RenameMachineParams::deserialize(params).map_err(map_err)?,
        ),
        MethodTag::DeleteMachine => ProviderRequest::DeleteMachine(
            MachineMutationParams::deserialize(params).map_err(map_err)?,
        ),
        MethodTag::RestoreMachine => ProviderRequest::RestoreMachine(
            MachineMutationParams::deserialize(params).map_err(map_err)?,
        ),
        MethodTag::PurgeMachine => ProviderRequest::PurgeMachine(
            MachineMutationParams::deserialize(params).map_err(map_err)?,
        ),
        MethodTag::CreateWorkspace => ProviderRequest::CreateWorkspace(
            CreateWorkspaceParams::deserialize(params).map_err(map_err)?,
        ),
        MethodTag::WorkspaceSnapshot => ProviderRequest::WorkspaceSnapshot(
            WorkspaceSnapshotParams::deserialize(params).map_err(map_err)?,
        ),
        MethodTag::RenameWorkspace => ProviderRequest::RenameWorkspace(
            RenameWorkspaceParams::deserialize(params).map_err(map_err)?,
        ),
        MethodTag::DeleteWorkspace => ProviderRequest::DeleteWorkspace(
            WorkspaceMutationParams::deserialize(params).map_err(map_err)?,
        ),
        MethodTag::RestoreWorkspace => ProviderRequest::RestoreWorkspace(
            WorkspaceMutationParams::deserialize(params).map_err(map_err)?,
        ),
        MethodTag::PurgeWorkspace => ProviderRequest::PurgeWorkspace(
            WorkspaceMutationParams::deserialize(params).map_err(map_err)?,
        ),
        MethodTag::InvokeAction => {
            ProviderRequest::InvokeAction(InvokeActionParams::deserialize(params).map_err(map_err)?)
        }
        MethodTag::CloseMachine => {
            ProviderRequest::CloseMachine(CloseMachineParams::deserialize(params).map_err(map_err)?)
        }
        MethodTag::LaneVmCreate => {
            ProviderRequest::LaneVmCreate(LaneVmCreateParams::deserialize(params).map_err(map_err)?)
        }
        MethodTag::LaneVmSuspend => ProviderRequest::LaneVmSuspend(
            LaneVmSuspendParams::deserialize(params).map_err(map_err)?,
        ),
        MethodTag::LaneVmResume => {
            ProviderRequest::LaneVmResume(LaneVmResumeParams::deserialize(params).map_err(map_err)?)
        }
        MethodTag::LaneVmMove => {
            ProviderRequest::LaneVmMove(LaneVmMoveParams::deserialize(params).map_err(map_err)?)
        }
        MethodTag::LaneVmDelete => ProviderRequest::LaneVmDelete(
            MachineMutationParams::deserialize(params).map_err(map_err)?,
        ),
    })
}

impl Serialize for RequestEnvelope {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let mut map = serializer.serialize_map(Some(5))?;
        map.serialize_entry("protocol", &self.protocol)?;
        map.serialize_entry("version", &self.version)?;
        map.serialize_entry("id", &self.id)?;
        serialize_request_entries(&mut map, &self.request)?;
        map.end()
    }
}

enum RequestEnvField {
    Protocol,
    Version,
    Id,
    Method,
    Params,
    Ignore,
}

impl<'de> Deserialize<'de> for RequestEnvField {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct FieldVisitor;
        impl Visitor<'_> for FieldVisitor {
            type Value = RequestEnvField;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("request envelope field name")
            }
            fn visit_str<E: de::Error>(self, value: &str) -> Result<Self::Value, E> {
                Ok(match value {
                    "protocol" => RequestEnvField::Protocol,
                    "version" => RequestEnvField::Version,
                    "id" => RequestEnvField::Id,
                    "method" => RequestEnvField::Method,
                    "params" => RequestEnvField::Params,
                    _ => RequestEnvField::Ignore,
                })
            }
        }
        deserializer.deserialize_identifier(FieldVisitor)
    }
}

impl<'de> Deserialize<'de> for RequestEnvelope {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct EnvelopeVisitor;

        impl<'de> Visitor<'de> for EnvelopeVisitor {
            type Value = RequestEnvelope;

            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("request envelope map")
            }

            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut protocol: Option<Protocol> = None;
                let mut version: Option<Version> = None;
                let mut id: Option<OpaqueId> = None;
                let mut method: Option<MethodTag> = None;
                let mut request: Option<ProviderRequest> = None;
                let mut buffered_params: Option<BufferedValue> = None;

                while let Some(field) = map.next_key::<RequestEnvField>()? {
                    match field {
                        RequestEnvField::Protocol => {
                            if protocol.is_some() {
                                return Err(A::Error::duplicate_field("protocol"));
                            }
                            protocol = Some(map.next_value()?);
                        }
                        RequestEnvField::Version => {
                            if version.is_some() {
                                return Err(A::Error::duplicate_field("version"));
                            }
                            version = Some(map.next_value()?);
                        }
                        RequestEnvField::Id => {
                            if id.is_some() {
                                return Err(A::Error::duplicate_field("id"));
                            }
                            id = Some(map.next_value()?);
                        }
                        RequestEnvField::Method => {
                            if method.is_some() {
                                return Err(A::Error::duplicate_field("method"));
                            }
                            method = Some(map.next_value()?);
                        }
                        RequestEnvField::Params => {
                            if request.is_some() || buffered_params.is_some() {
                                return Err(A::Error::duplicate_field("params"));
                            }
                            if let Some(m) = method {
                                request = Some(decode_request_params_from_map(m, &mut map)?);
                            } else {
                                buffered_params = Some(map.next_value()?);
                            }
                        }
                        RequestEnvField::Ignore => {
                            let _: IgnoredAny = map.next_value()?;
                        }
                    }
                }

                let protocol = protocol.ok_or_else(|| A::Error::missing_field("protocol"))?;
                let version = version.ok_or_else(|| A::Error::missing_field("version"))?;
                let id = id.ok_or_else(|| A::Error::missing_field("id"))?;
                let request = match (request, method, buffered_params) {
                    (Some(req), _, _) => req,
                    (None, Some(m), Some(raw)) => decode_request_params_buffered(m, raw)?,
                    (None, None, _) => return Err(A::Error::missing_field("method")),
                    (None, Some(_), None) => return Err(A::Error::missing_field("params")),
                };
                Ok(RequestEnvelope { protocol, version, id, request })
            }
        }

        deserializer.deserialize_map(EnvelopeVisitor)
    }
}

