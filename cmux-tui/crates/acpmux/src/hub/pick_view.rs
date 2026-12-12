//! Part of `Hub`, declared from `hub/health_view.rs`. The model picker's rule over the daemon RPC
//! (`_acpmux/pick/next`, `pick_rule.rs`): the pane sends the pick it shows, one change and what
//! each harness and account offers; the hub answers the next pick, whole, and keeps what the rule
//! remembers (each harness's last account and model, each tab's last harness, each place's pick).
//! That memory is saved beside the daemon's config (`pick-memory.json`), so a restarted or updated
//! daemon still brings a harness back on its last account and model; a config built in code (no
//! path) keeps it in memory only.

use super::*;

/// The rule's memory per hub (keyed by its address): the daemon runs one hub, a test process
/// several. Kept here rather than on `Hub`, whose file is past its size bound.
static MEMORY: std::sync::LazyLock<std::sync::Mutex<std::collections::HashMap<usize, Kept>>> =
    std::sync::LazyLock::new(Default::default);

const FILE: &str = "pick-memory.json";

#[derive(Default)]
struct Kept {
    memory: crate::pick_rule::Memory,
    /// Where it is saved, once read from there; None until then, and for a config with no path.
    file: Option<PathBuf>,
    /// The saved memory was read (or there is none to read): from then on each answer saves it.
    loaded: bool,
}

impl Hub {
    /// `_acpmux/pick/next {current, change, offers}` -> `{pick, code?, reason?}`.
    pub fn next_pick(&self, params: &Value) -> Result<Value, RpcError> {
        let request: crate::pick_rule::Request = serde_json::from_value(params.clone())
            .map_err(|e| RpcError::invalid_params(format!("pick/next: {e}")))?;
        let key = self as *const Hub as usize;
        let outcome = {
            let mut all = MEMORY.lock().unwrap_or_else(|e| e.into_inner());
            let kept = all.entry(key).or_default();
            if !kept.loaded {
                self.load_pick_memory(kept);
            }
            let outcome = crate::pick_rule::next(
                &mut kept.memory,
                &request.current,
                &request.change,
                &request.offers,
            );
            // Persist in the same order as the memory mutations. Releasing the lock here
            // would let two RPCs race on the temporary file or publish an older snapshot last.
            if let Some(file) = &kept.file {
                save_pick_memory(file, &kept.memory.to_saved());
            }
            outcome
        };
        serde_json::to_value(outcome).map_err(|e| RpcError::internal(e.to_string()))
    }

    /// Reads the saved memory into `kept` the first time the rule runs. A config lock held by a
    /// writer leaves it for the next ask rather than wait here (this runs on the RPC's thread).
    fn load_pick_memory(&self, kept: &mut Kept) {
        let Ok(cfg) = self.config.try_read() else { return };
        kept.loaded = true;
        let Some(file) = cfg.path.as_deref().and_then(Path::parent).map(|dir| dir.join(FILE))
        else {
            return;
        };
        drop(cfg);
        if let Some(saved) = std::fs::read(&file)
            .ok()
            .and_then(|bytes| serde_json::from_slice::<crate::pick_rule::Saved>(&bytes).ok())
        {
            kept.memory = crate::pick_rule::Memory::from_saved(saved);
        }
        kept.file = Some(file);
    }
}

/// Writes the memory whole (a temporary file renamed over the old one, so a daemon killed while
/// writing leaves the previous memory, never half of one). A failed write keeps the memory in
/// this process; the next answer tries again.
fn save_pick_memory(file: &Path, saved: &crate::pick_rule::Saved) {
    let Ok(bytes) = serde_json::to_vec(saved) else { return };
    let tmp = file.with_extension(format!("json.{}.tmp", std::process::id()));
    if std::fs::write(&tmp, bytes).is_ok() && std::fs::rename(&tmp, file).is_err() {
        let _ = std::fs::remove_file(&tmp);
    }
}
