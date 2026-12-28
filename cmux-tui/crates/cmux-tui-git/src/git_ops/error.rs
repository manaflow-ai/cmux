//! Protocol-agnostic error value for pure git operations extracted from
//! `cmux-tui-core`. `cmux-tui-core` converts [`GitOpError`] into
//! `ResourceError` at its RPC boundary so catalog contract validation stays
//! in one place without duplicating JSON catalogs.

use std::path::Path;

use cmux_git::run::GitFailure;
use cmux_git::{OpenError, Repository};
use serde_json::{Value, json};

#[derive(Debug, Clone, PartialEq)]
pub enum GitOpError {
    OperationFailed {
        operation: String,
        reason: String,
        extra: Value,
    },
    ValidationInvalid {
        field: Option<String>,
        message: String,
    },
    NotFound {
        kind: String,
        id: String,
    },
}

impl GitOpError {
    pub fn operation_failed(
        operation: impl Into<String>,
        reason: impl Into<String>,
        extra: Value,
    ) -> Self {
        Self::OperationFailed {
            operation: operation.into(),
            reason: reason.into(),
            extra,
        }
    }

    pub fn validation_invalid(field: Option<&str>, message: impl Into<String>) -> Self {
        Self::ValidationInvalid {
            field: field.map(str::to_owned),
            message: message.into(),
        }
    }

    pub fn not_found(kind: impl Into<String>, id: impl Into<String>) -> Self {
        Self::NotFound {
            kind: kind.into(),
            id: id.into(),
        }
    }
}

pub fn clamp(count: u64) -> u32 {
    u32::try_from(count).unwrap_or(u32::MAX)
}

pub fn not_a_repository(operation: &'static str, directory: &Path) -> GitOpError {
    GitOpError::operation_failed(
        operation,
        format!("{} is not in a git repository", directory.display()),
        json!({"code":"not_a_repository","path":directory.to_string_lossy()}),
    )
}

pub fn git_failed(operation: &'static str, failure: &GitFailure) -> GitOpError {
    GitOpError::operation_failed(operation, failure.reason(), json!({"code":"git_failed"}))
}

pub fn open_failed(operation: &'static str, directory: &Path, error: OpenError) -> GitOpError {
    match error {
        OpenError::NotARepository => not_a_repository(operation, directory),
        OpenError::Git(failure) => git_failed(operation, &failure),
    }
}

/// The repository `directory` is in, as `operation`'s errors.
pub fn open_repository(directory: &Path, operation: &'static str) -> Result<Repository, GitOpError> {
    Repository::open(directory).map_err(|error| open_failed(operation, directory, error))
}
