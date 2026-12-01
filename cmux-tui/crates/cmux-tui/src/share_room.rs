//! Stubbed share room URL configuration (Cloud VM crates removed).

#![allow(dead_code)]

pub(crate) const ENV: &str = "CMUX_SHARE_ROOM_URL";

pub(crate) fn url() -> Option<String> {
    std::env::var(ENV).ok().filter(|v| !v.trim().is_empty())
}

pub(crate) fn app_scheme() -> Option<String> {
    None
}
