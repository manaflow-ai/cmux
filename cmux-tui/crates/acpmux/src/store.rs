//! Thin facade re-exporting [`acpmux_store::store`], wiring `acpmux` runtime hooks
//! (`perf_watch::LogPass`, `gauges::mark`, and `rows::RowTable` compaction verification),
//! plus `acpmux`-coupled integration tests and the harness-home `claude_store` lookup.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::Once;

pub use acpmux_store::store::*;

struct RowTableReadBack {
    table: crate::rows::RowTable,
    sink: Vec<crate::rows::Patch>,
}

impl ReadBackFolder for RowTableReadBack {
    fn fold(&mut self, line: &[u8]) {
        if let Ok(record) = serde_json::from_slice::<EventRecord>(line) {
            self.table.apply(&record, &mut self.sink);
            self.sink.clear();
        }
    }

    fn finish(self: Box<Self>) -> ChatDigest {
        let mut digest: u64 = 0xcbf2_9ce4_8422_2325;
        for row in self.table.rows() {
            for byte in serde_json::to_vec(row).unwrap_or_default() {
                digest ^= u64::from(byte);
                digest = digest.wrapping_mul(0x0100_0000_01b3);
            }
        }
        ChatDigest { rows: self.table.rows().len() as u64, digest }
    }
}

/// Install `acpmux`'s process-global hooks into `acpmux-store` (idempotent).
pub(crate) fn ensure_hooks() {
    static INIT: Once = Once::new();
    INIT.call_once(|| {
        acpmux_store::gauges::register_mark_hook(|label| crate::gauges::global().mark(label));
        acpmux_store::store::register_read_back_factory(|| {
            Box::new(RowTableReadBack {
                table: crate::rows::RowTable::default(),
                sink: Vec::new(),
            })
        });
    });
}

pub fn open(config: &crate::config::StoreConfig, root: &Path) -> anyhow::Result<Box<dyn Store>> {
    ensure_hooks();
    acpmux_store::store::open(config, root)
}

pub fn catch_up_journal(config: &crate::config::StoreConfig, home: &Path) -> anyhow::Result<()> {
    ensure_hooks();
    acpmux_store::store::catch_up_journal(config, home)
}

/// The Claude store this session's harness reads when it spawns on a profile with `env`.
pub fn claude_store(meta: &SessionMeta, env: &BTreeMap<String, String>) -> PathBuf {
    let mut env = env.clone();
    meta.apply_chat_store(&mut env);
    crate::adopt::HarnessHomes::from_env().with_env(&[&env]).claude
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "store"]
mod cold_tests_wrap {
    #[allow(unused_imports)]
    use super::cold::*;
    #[allow(unused_imports)]
    use super::*;
    #[path = "cold_tests.rs"]
    mod tests;
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "store"]
mod deferred_tests_wrap {
    #[allow(unused_imports)]
    use super::deferred::*;
    #[allow(unused_imports)]
    use super::*;
    #[path = "deferred_tests.rs"]
    mod tests;
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "store"]
mod shared_value_tests_wrap {
    #[allow(unused_imports)]
    use super::shared_value::*;
    #[allow(unused_imports)]
    use super::*;
    #[path = "shared_value_tests.rs"]
    mod tests;
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "store"]
mod text_index_tests_wrap {
    #[allow(unused_imports)]
    use super::text_index::*;
    #[allow(unused_imports)]
    use super::*;
    #[path = "text_index_tests.rs"]
    mod tests;
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "store/no_rolling_summary_tests.rs"]
mod no_rolling_summary_tests;

#[cfg(all(test, acpmux_tests_rest))]
#[path = "store/bounded_hold_waits_tests.rs"]
mod bounded_hold_waits_tests;
