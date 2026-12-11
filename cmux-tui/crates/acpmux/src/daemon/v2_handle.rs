//! v2's handle for the daemon's config (`daemon.rs`).

use crate::config::Config;

/// v2's handle for `config`: none while `acpmux.v2` is empty. It holds a chat registry only when
/// the daemon writes books: `books` in the set and a store on disk (a store in memory makes no
/// registry and no books).
pub(crate) fn v2_handle(config: &Config) -> Option<std::sync::Arc<acpmux_core::life::V2>> {
    if config.acpmux_v2.is_empty() {
        return None;
    }
    let (hub, writer) = acpmux_core::hub::Hub::new(acpmux_book::index::SummaryIndex::new());
    let surfaces: std::collections::HashSet<String> =
        config.acpmux_v2.enabled().into_iter().map(str::to_owned).collect();
    let books = surfaces.contains("books") && config.store.mode != crate::config::StoreMode::Memory;
    let v2 = acpmux_core::life::V2::with_surfaces(hub, writer, surfaces);
    let v2 = if books { v2.with_registry(acpmux_core::registry::Registry::new()) } else { v2 };
    Some(std::sync::Arc::new(v2))
}
