//! The platform's routes through the generated client (`cmux_cloud_client`), as this caller.

use crate::block_on::BlockOnErased as _;
use cmux_cloud_client::{ByteStream, Client, Error, FailedCall, ResponseValue};
use serde_json::Value;

use super::{CallError, Platform, known_code, refusals};

impl CallError {
    /// A refusal as the platform answered it.
    pub(super) fn refused(status: u16, retry_after: Option<&str>, body: &[u8]) -> Self {
        let parsed: Value = serde_json::from_slice(body).unwrap_or_default();
        let code = parsed
            .get("code")
            .or_else(|| parsed.get("error").and_then(|e| e.get("code")))
            .and_then(Value::as_str);
        let facts = Some(refusals::Facts::read(Some(&parsed), retry_after));
        Self::Status { status, code: known_code(code), facts }
    }
}

impl Platform {
    /// Sends one generated call within this caller's deadline. A refusal reads the same as one from
    /// [`Platform::post`].
    pub(crate) fn send<T, F>(&self, call: impl FnOnce(Client) -> F) -> Result<T, CallError>
    where
        F: Future<Output = Result<ResponseValue<T>, Error<ByteStream>>>,
    {
        let client = cmux_cloud_client::client_for(
            &self.origin,
            Some(&self.credential),
            self.team.as_deref(),
            concat!("cmux/", env!("CARGO_PKG_VERSION")),
            self.timeout,
        )
        .map_err(|e| CallError::Unreachable(e.to_string()))?;
        self.runtime.block_on_erased(async {
            match call(client).await {
                Ok(answer) => Ok(answer.into_inner()),
                Err(error) => Err(match FailedCall::read(error).await {
                    FailedCall::Refused { status, retry_after, body } => {
                        CallError::refused(status, retry_after.as_deref(), &body)
                    }
                    FailedCall::Unreachable(e) => {
                        CallError::Unreachable(e.without_url().to_string())
                    }
                    FailedCall::Unreadable(_) => CallError::Unreadable(200),
                }),
            }
        })
    }
}
