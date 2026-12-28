//! `language_packs.ensure`: pure downloader/verifier in `cmux_tui_hosts::language_packs`,
//! with `ResourceError` request parsing here.

#[cfg(unix)]
pub use cmux_tui_hosts::language_packs::hex;
pub use cmux_tui_hosts::language_packs::{
    CAPABILITY, Code, OPERATION, Pack, Request, allowed_url, ensure, install, is_complete,
    is_sha256,
};

use serde_json::{Map, Value};

use crate::resource::ResourceError;

/// The request in `fields` (the catalog already checked the types): both paths absolute and
/// without `..`. Errors never echo a path.
pub(crate) fn parse_request(fields: &Map<String, Value>) -> Result<Request, ResourceError> {
    cmux_tui_hosts::language_packs::parse_request(fields)
        .map_err(|err| ResourceError::validation_invalid(Some(err.field), err.message))
}
