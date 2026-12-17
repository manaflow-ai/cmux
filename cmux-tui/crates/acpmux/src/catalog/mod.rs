//! The curated model and harness catalog (MODEL-CATALOG-CURATED-PROXY):
//! which harnesses the pickers list and which models each offers, so a new
//! model reaches users without an app or acpmux update.
//!
//! Sources, the first that holds a valid copy wins:
//! 1. the last good copy fetched from [`fetch::CATALOG_URL`], kept in
//!    `$ACPMUX_HOME/catalog/models-v1.json` (written atomically);
//! 2. the copy bundled in this binary (`catalog/models-v1.json`, generated
//!    from `web/data/model-catalog` by `web/tools/refresh-model-catalog-snapshot.ts`).
//!
//! A stored copy older than the bundled one (an app update shipped newer
//! data) loses to it. The daemon reads no other host for models: the catalog
//! servers read models.dev and project it through cmux's rules
//! (`web/services/model-catalog`), so a new model reaches the pickers with the
//! next publish. The daemon fetches at start and every hour with If-None-Match;
//! `catalog.refresh` fetches now. A body that is too big, not valid, or of a
//! newer major schema version never replaces the current copy. Every change
//! is announced to every connection as `catalog.changed`.

use cmux_json::JsonSet as _;

pub mod fetch;
pub mod schema;

use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, PoisonError};
use std::time::Duration;

use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use tokio::sync::broadcast;

pub use fetch::{FetchOutcome, Fetcher, HttpsFetcher};
pub use schema::{Catalog, CatalogError, CatalogHarness, HarnessModel, ModelInfo};

/// `catalog.get {}`: the catalog in use, `{catalog, ...summary}`.
pub const RPC_GET: &str = "catalog.get";
/// `catalog.refresh {}`: fetch now. Reply: [`CatalogService::summary`] plus `changed` and, when the fetch failed, `error`.
pub const RPC_REFRESH: &str = "catalog.refresh";
/// `catalog.changed {schemaVersion, generatedAt, source, delivery}`: sent to every connection when the catalog in use changes.
pub const EVENT_CHANGED: &str = "catalog.changed";
/// How often the daemon checks for a new catalog: each check is a conditional GET that costs no
/// body when nothing changed, so a newly published catalog shows within the hour.
pub const REFRESH_EVERY: Duration = Duration::from_secs(60 * 60);
/// A refresh request within this long of the last network read answers from the current copy.
pub const MIN_FETCH_SPACING: Duration = Duration::from_secs(10);
const STORE_FILE: &str = "models-v1.json";

/// The copy bundled at build time.
pub static BUNDLED: cmux_embed::PackedStr =
    cmux_embed::packed_str!(include_str!("../../catalog/models-v1.json"));

/// Where the catalog in use came from.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Source {
    Bundled,
    Stored,
    Fetched,
}

/// The stored file: the catalog body as the server sent it, with its ETag.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct StoredCopy {
    etag: Option<String>,
    fetched_at_ms: u64,
    catalog: Value,
}

struct State {
    /// The catalog in use: `base` without its disabled models.
    catalog: Arc<Catalog>,
    /// The fetched, stored or bundled copy.
    base: Arc<Catalog>,
    source: Source,
    etag: Option<String>,
    fetched_at_ms: Option<u64>,
    last_error: Option<String>,
    last_fetch: Option<std::time::Instant>,
}

pub struct CatalogService {
    state: Mutex<State>,
    dir: Mutex<Option<PathBuf>>,
    fetcher: Mutex<Option<Arc<dyn Fetcher>>>,
    /// One network read at a time.
    refreshing: tokio::sync::Mutex<()>,
    changed: broadcast::Sender<Value>,
}

fn now_ms() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

/// The bundled copy. It is checked by a test, so a bad one never ships; if it
/// still fails to read, the catalog is empty and harnesses keep their own lists.
fn bundled() -> Catalog {
    schema::parse(BUNDLED.inflate().as_bytes()).unwrap_or_else(|e| {
        tracing::error!("the bundled model catalog does not read: {e}");
        Catalog {
            schema_version: schema::SCHEMA_VERSION,
            generated_at: "1970-01-01T00:00:00.000Z".into(),
            source: "snapshot".into(),
            harnesses: Vec::new(),
            models: Default::default(),
            providers: Default::default(),
            search_words: None,
        }
    })
}

/// Writes `bytes` to `path` through a temporary file in the same folder, so a reader sees the old
/// or the new file ([`crate::config::write_atomic`], which also removes the copies of a writer
/// stopped before its rename).
fn write_atomically(path: &Path, bytes: &[u8]) -> std::io::Result<()> {
    let dir = path.parent().ok_or_else(|| std::io::Error::other("no parent folder"))?;
    // A refresh that ends after the home was lost never makes it again (`config::mark_home_lost`).
    crate::config::refuse_lost_home(path).map_err(std::io::Error::other)?;
    // Through the folder this daemon holds (`home_fs`): a home replaced after the check never
    // gets the file. Owner-only whatever the umask, like the rest of the acpmux home.
    crate::home_fs::create_dir_all(dir, 0o700)?;
    crate::config::write_atomic_checked(path, bytes).map_err(std::io::Error::other)
}

/// A model id without its numeric version segments: `"model-1-a"` and `"model-2-a"` are both
/// `"model-a"`, while a suffixed variant `"model-2-a-specialized"` is `"model-a-specialized"`.
pub(crate) fn release_line(id: &str) -> String {
    let id = id.rsplit('/').next().unwrap_or(id);
    let parts: Vec<&str> = id
        .split('-')
        .filter(|part| !part.chars().all(|c| c.is_ascii_digit() || c == '.'))
        .collect();
    parts.join("-")
}

/// Whether `model` in `harness` is a specialized sub-line variant of another listed model in the
/// same catalog family (for example `model-2-a-specialized` alongside `model-2-a` in family
/// `model-a`). Such variants can carry a later feed release date than the flagship line, so
/// leaving them in an unprobed catalog fallback places them ahead of the default model.
pub(crate) fn is_specialized_variant(
    model: &HarnessModel,
    harness: &CatalogHarness,
    catalog: &Catalog,
) -> bool {
    if harness.model_source != "catalog"
        || harness.runs_any_model == Some(true)
        || harness.feed.as_ref().is_some_and(|f| f.group_by_provider == Some(true))
        || harness.default_model.as_deref() == Some(model.id.as_str())
    {
        return false;
    }
    let Some(fam) = model
        .reference
        .as_deref()
        .and_then(|r| catalog.models.get(r))
        .and_then(|info| info.family.as_deref())
        .filter(|f| !f.is_empty())
    else {
        return false;
    };
    let line = release_line(&model.id);
    if !line.strip_prefix(fam).is_some_and(|rest| rest.starts_with('-')) {
        return false;
    }
    harness.models.iter().any(|base| {
        base.id != model.id
            && model.id.strip_prefix(&base.id).is_some_and(|rest| rest.starts_with('-'))
            && base
                .reference
                .as_deref()
                .and_then(|r| catalog.models.get(r))
                .and_then(|info| info.family.as_deref())
                == Some(fam)
            && release_line(&base.id) == fam
    })
}

/// Drops every model row marked `disabled` (the live catalog's kill switch) from `catalog`. Their
/// ids go to [`schema::CatalogHarness::disabled`]; a default model that is disabled is cleared.
fn drop_disabled(catalog: &mut Catalog) {
    for harness in &mut catalog.harnesses {
        let (off, on): (Vec<_>, Vec<_>) = std::mem::take(&mut harness.models)
            .into_iter()
            .partition(|m| m.status.as_deref() == Some("disabled"));
        harness.models = on;
        harness.disabled = off.into_iter().map(|m| m.id).collect();
        if harness.default_model.as_ref().is_some_and(|d| harness.disabled.contains(d)) {
            harness.default_model = None;
        }
    }
}

/// Omits specialized sub-line variants from each catalog harness's fallback model list while
/// keeping their metadata in `catalog.models` so a harness that explicitly reports one still
/// displays it with full metadata.
fn drop_specialized_variants(catalog: &mut Catalog) {
    let snapshot = catalog.clone();
    for (harness, view) in catalog.harnesses.iter_mut().zip(snapshot.harnesses.iter()) {
        harness.models.retain(|m| !is_specialized_variant(m, view, &snapshot));
    }
}

fn normalize_in_use(catalog: &mut Catalog) {
    drop_disabled(catalog);
    drop_specialized_variants(catalog);
}

impl State {
    /// Takes `base` as the copy in use, with its disabled rows and specialized variants omitted.
    fn set_base(&mut self, base: Catalog) {
        let mut catalog = base.clone();
        normalize_in_use(&mut catalog);
        self.catalog = Arc::new(catalog);
        self.base = Arc::new(base);
    }
}

impl Default for CatalogService {
    fn default() -> Self {
        Self::new()
    }
}

impl CatalogService {
    /// The bundled copy, no stored copy, no fetcher.
    pub fn new() -> Self {
        Self::with_bundled(bundled())
    }

    /// Starts from `catalog` as the bundled copy (tests).
    pub fn with_bundled(catalog: Catalog) -> Self {
        let mut in_use = catalog.clone();
        normalize_in_use(&mut in_use);
        Self {
            state: Mutex::new(State {
                base: Arc::new(catalog),
                catalog: Arc::new(in_use),
                source: Source::Bundled,
                etag: None,
                fetched_at_ms: None,
                last_error: None,
                last_fetch: None,
            }),
            dir: Mutex::new(None),
            fetcher: Mutex::new(None),
            refreshing: tokio::sync::Mutex::new(()),
            changed: broadcast::channel(16).0,
        }
    }

    fn state(&self) -> std::sync::MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Keeps copies in `dir` and fetches with `fetcher` (None: never fetches); loads the
    /// stored copy when it is valid and not older than the one in use.
    pub fn attach(&self, dir: PathBuf, fetcher: Option<Arc<dyn Fetcher>>) {
        let stored = std::fs::read(dir.join(STORE_FILE)).ok().and_then(|bytes| {
            let copy: StoredCopy = serde_json::from_slice(&bytes).ok()?;
            let body = serde_json::to_vec(&copy.catalog).ok()?;
            match schema::parse(&body) {
                Ok(catalog) => Some((catalog, copy)),
                Err(e) => {
                    tracing::warn!("the stored model catalog is not used: {e}");
                    None
                }
            }
        });
        *self.dir.lock().unwrap_or_else(PoisonError::into_inner) = Some(dir);
        *self.fetcher.lock().unwrap_or_else(PoisonError::into_inner) = fetcher;
        if let Some((catalog, copy)) = stored {
            let mut state = self.state();
            // ISO-8601 UTC strings of the same shape order as text.
            if catalog.generated_at >= state.base.generated_at {
                state.set_base(catalog);
                state.source = Source::Stored;
                state.etag = copy.etag;
                state.fetched_at_ms = Some(copy.fetched_at_ms);
            }
        }
    }

    /// The daemon's network reads: the cmux catalog URLs ([`HttpsFetcher::current`]) and no
    /// other host. Those servers serve models.dev already projected through cmux's rules.
    pub fn attach_daemon(&self, dir: PathBuf) {
        self.attach(dir, Some(Arc::new(HttpsFetcher::current())));
    }

    /// The catalog in use.
    pub fn current(&self) -> Arc<Catalog> {
        self.state().catalog.clone()
    }

    /// The catalog entry for a harness profile: the entry with its name as id, else one
    /// that lists its family.
    pub fn harness(&self, name: &str, family: &str) -> Option<CatalogHarness> {
        let catalog = self.current();
        let by_id = catalog.harnesses.iter().find(|h| h.id == name);
        by_id
            .or_else(|| catalog.harnesses.iter().find(|h| h.families.iter().any(|f| f == family)))
            .cloned()
    }

    /// `{schemaVersion, generatedAt, source, delivery, fetchedAt?}` of the catalog in use.
    /// `source` is the server's (`live` or `snapshot`); `delivery` is where this daemon got it.
    pub fn summary(&self) -> Value {
        let state = self.state();
        let mut v = json!({"schemaVersion": state.catalog.schema_version, "generatedAt": state.catalog.generated_at, "source": state.catalog.source, "delivery": state.source});
        if let Some(at) = state.fetched_at_ms {
            v.set("fetchedAt", json!(at));
        }
        v
    }

    /// `catalog.get`: the whole document in use and its summary.
    pub fn get(&self) -> Value {
        let mut v = self.summary();
        v.set("catalog", serde_json::to_value(&*self.current()).unwrap_or(Value::Null));
        v
    }

    pub fn subscribe(&self) -> broadcast::Receiver<Value> {
        self.changed.subscribe()
    }

    /// Takes a fetched body when it is valid; true when the catalog in use changed.
    fn accept(&self, body: &[u8], etag: Option<String>) -> Result<bool, CatalogError> {
        let catalog = schema::parse(body)?;
        let fetched_at = now_ms();
        let (changed, etag_changed) = {
            let mut state = self.state();
            let before = state.catalog.clone();
            let etag_changed = state.etag != etag;
            state.set_base(catalog);
            let changed = *before != *state.catalog;
            state.source = Source::Fetched;
            state.etag = etag.clone();
            state.fetched_at_ms = Some(fetched_at);
            (changed, etag_changed)
        };
        if !changed && !etag_changed {
            return Ok(false);
        }
        let dir = self.dir.lock().unwrap_or_else(PoisonError::into_inner).clone();
        if let Some(dir) = dir {
            let raw: Value = serde_json::from_slice(body).unwrap_or(Value::Null);
            let copy = StoredCopy { etag, fetched_at_ms: fetched_at, catalog: raw };
            match serde_json::to_vec(&copy) {
                Ok(bytes) => {
                    if let Err(e) = write_atomically(&dir.join(STORE_FILE), &bytes) {
                        tracing::warn!("the model catalog could not be stored: {e}");
                    }
                }
                Err(e) => tracing::warn!("the model catalog could not be stored: {e}"),
            }
        }
        Ok(changed)
    }

    /// Fetches the catalog now. `force` skips [`MIN_FETCH_SPACING`]. Never fails: a fetch error is in `error`.
    pub async fn refresh(&self, force: bool) -> Value {
        let _one = self.refreshing.lock().await;
        let fetcher = self.fetcher.lock().unwrap_or_else(PoisonError::into_inner).clone();
        let recent = self.state().last_fetch.is_some_and(|at| at.elapsed() < MIN_FETCH_SPACING);
        let (changed, error) = match fetcher {
            None => (false, Some("this daemon does not fetch the model catalog".to_owned())),
            Some(_) if recent && !force => (false, self.state().last_error.clone()),
            Some(fetcher) => self.fetch_once(fetcher.as_ref()).await,
        };
        let mut reply = self.summary();
        reply.set("changed", json!(changed));
        if let Some(error) = error {
            reply.set("error", json!(error));
        }
        if changed {
            let _ = self.changed.send(self.summary());
        }
        reply
    }

    async fn fetch_once(&self, fetcher: &dyn Fetcher) -> (bool, Option<String>) {
        let etag = self.state().etag.clone();
        let outcome = fetcher.fetch(etag.as_deref()).await;
        let result = match outcome {
            Ok(FetchOutcome::NotModified) => Ok(false),
            Ok(FetchOutcome::Body { body, etag }) => {
                self.accept(&body, etag).map_err(|e| e.to_string())
            }
            Err(e) => Err(e),
        };
        {
            let mut state = self.state();
            state.last_fetch = Some(std::time::Instant::now());
            state.last_error = result.as_ref().err().cloned();
        }
        // Logged with the state unlocked: a log write can wait (stdout a full pipe), and every
        // request that reads the catalog in use takes this lock (`log_lock_tests.rs`).
        match result {
            Ok(changed) => (changed, None),
            Err(e) => {
                tracing::warn!("model catalog refresh: {e}; keeping the current copy");
                (false, Some(e))
            }
        }
    }

    /// Fetches at once and then every [`REFRESH_EVERY`], until the task is dropped.
    pub async fn run(self: Arc<Self>) {
        let mut every = tokio::time::interval(REFRESH_EVERY);
        every.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        loop {
            every.tick().await;
            self.refresh(true).await;
        }
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "log_lock_tests.rs"]
mod log_lock_tests;

#[cfg(all(test, acpmux_tests_rest))]
#[path = "service_tests.rs"]
mod service_tests;
