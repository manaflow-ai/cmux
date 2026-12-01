//! Stubbed Cloud environment resolver (Cloud VM crates removed).

#![allow(dead_code)]

#[derive(Clone, Debug, Default)]
pub(crate) struct Selection {
    pub(crate) name: String,
    pub(crate) api_origin: String,
    pub(crate) platform_origin: String,
    pub(crate) share_origin: String,
}

pub(crate) fn current() -> Result<Option<Selection>, String> {
    Ok(None)
}
