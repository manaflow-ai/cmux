//! Names the state handlers share with the multiplexer.

pub use std::sync::Arc;

pub use anyhow::Context;
pub use serde_json::Value;

pub use crate::model::State;
pub use crate::resource::{ContentPublicId, ResourceError, TabPublicId, WorkspacePublicId};
pub use crate::resource_mutation::ResourceMutationPlan;
pub use crate::resource_selector::{
    ResolvedResourceSlots, ResourceSelectorContext, resolve_resource_selectors,
};
pub use crate::workspace_registry::{
    ResourcePatchCommit, ResourceWorkspaceLedger, WorkspaceMutation,
};
pub use crate::{PaneId, ScreenId, SurfaceId, SurfaceKind, WorkspaceId};
