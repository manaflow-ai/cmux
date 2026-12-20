//! Lean `engine` surface compiled when the `engine` feature is disabled: shared output/context
//! types and pure string/schema helpers used by `tools` and `stop` without the PNG/JPEG runtime.

#[path = "engine_types.rs"]
mod engine_types;

pub use crate::limits::BATCH_MAX;
pub use crate::policy::OriginKind as Origin;
pub(crate) use engine_types::{BATCHABLE, set_key};
pub use engine_types::{CallContext, LABEL_MAX_CHARS, OUTLINE_META, ToolOutput, safe_label};
