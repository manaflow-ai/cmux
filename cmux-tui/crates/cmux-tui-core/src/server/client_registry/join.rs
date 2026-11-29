//! What a client said about itself when it joined (`set-client-info`): its
//! release, how it was installed, the API revision it declared, and the
//! capabilities it advertised that this daemon does not know.
//!
//! Compatibility rule 1 (hq `docs/rfd/drafts/compat-rules-capabilities.md`):
//! a server keeps an inventory of the builds connected to it, so a deploy or
//! a capability retirement can see which older clients are still out there
//! before it moves past them. Until now the daemon used `version` and
//! `install` only to word a refusal and dropped every capability it did not
//! know, so an older or newer client left no trace. `list-clients` now
//! carries this record as `join`.

use serde_json::{Value, json};
use std::collections::{BTreeSet, HashSet};

/// At most this many unknown capability names are kept per client.
pub(in crate::server) const UNKNOWN_CAPABILITY_LIMIT: usize = 64;
/// Each kept name, version or install is cut to this many characters.
const LABEL_LIMIT: usize = 64;

#[derive(Default)]
pub(in crate::server) struct ClientJoin {
    pub(in crate::server) version: Option<String>,
    pub(in crate::server) install: Option<String>,
    pub(in crate::server) api_revision: Option<u32>,
    /// Advertised, but not a capability this build negotiates: a newer
    /// client's feature, or an older one's retired name.
    pub(in crate::server) unknown_capabilities: BTreeSet<String>,
    /// Unknown names past [`UNKNOWN_CAPABILITY_LIMIT`], counted, not kept.
    pub(in crate::server) unknown_capabilities_dropped: usize,
}

fn label(value: String) -> String {
    value.chars().filter(|c| !c.is_control()).take(LABEL_LIMIT).collect()
}

impl ClientJoin {
    /// Merge one `set-client-info`: absent fields keep their previous value.
    pub(in crate::server) fn record(
        &mut self,
        version: Option<String>,
        install: Option<String>,
        api_revision: Option<u32>,
        advertised: Option<&[String]>,
        kept: &HashSet<String>,
    ) {
        if let Some(version) = version {
            self.version = Some(label(version));
        }
        if let Some(install) = install {
            self.install = Some(label(install));
        }
        if api_revision.is_some() {
            self.api_revision = api_revision;
        }
        for name in advertised.unwrap_or_default() {
            if kept.contains(name) {
                continue;
            }
            let name = label(name.clone());
            if self.unknown_capabilities.contains(&name) {
                continue;
            }
            if self.unknown_capabilities.len() < UNKNOWN_CAPABILITY_LIMIT {
                self.unknown_capabilities.insert(name);
            } else {
                self.unknown_capabilities_dropped += 1;
            }
        }
    }

    /// `list-clients`' `join`: null fields for what the client never said.
    pub(in crate::server) fn json(&self) -> Value {
        json!({
            "version": self.version,
            "install": self.install,
            "api_revision": self.api_revision,
            "unknown_capabilities": self.unknown_capabilities,
            "unknown_capabilities_dropped": self.unknown_capabilities_dropped,
        })
    }
}

#[cfg(test)]
#[path = "join_tests.rs"]
mod tests;
