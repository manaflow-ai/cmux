//! Runtime NEXT Cloud environment selection.
//!
//! This crate is deliberately independent of the app shell.  It owns the one
//! backend allowlist and client-config cache used by the CLI, daemon and Swift bridge. It persists only
//! the selected environment name and sign-in revision. Secrets (Stack tokens) remain in the
//! environment-specific Keychain namespace owned by the app.

mod client_config;
pub mod launch;
mod state_root;

pub use client_config::{
    ADVANCED_CREATE_FIELDS, ClientConfig, ConfigSource, check_create_capabilities,
};
pub use state_root::{STATE_ROOT_ENV, run_segment, state_root, state_root_from_env};

use serde::{Deserialize, Serialize};
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::ops::Deref;
#[cfg(unix)]
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{SystemTime, UNIX_EPOCH};

const STATE_FILE: &str = "cloud-environment.json";
/// A dev build's own backend, written by the tag's hand-off (`cmux-next-ios/scripts/review.sh
/// --backend`) next to [`STATE_FILE`]: `{"backend": "<origin or name>"}`. Read only by dev bundles
/// ([`is_dev_bundle`]); a release, RC or NIGHTLY bundle never looks for it.
pub const BACKEND_FILE: &str = "backend.json";
const DEV_BUNDLE: &str = "com.cmuxterm.app.debug";
const NIGHTLY_BUNDLE: &str = "com.cmuxterm.app.nightly.cmux-next";
/// The bundle id shipped NEXT Nightly builds carry (`nightly-next`).
const SHIPPED_NIGHTLY_BUNDLE: &str = "com.cmuxterm.app.nightly";

/// A supported NEXT Cloud deployment.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Environment {
    Local,
    /// An explicit loopback API origin; the backend supplies the other origins.
    LocalOrigin(String),
    Dev,
    Preview(u32),
    Staging,
    Prod,
    /// A dev build's own backend: one tag's `wrangler dev` stack on the dev VM, by its tailnet origin
    /// (`https://<host>.<tailnet>.ts.net[:port]`) or its public one (`https://api.s<N>.wdev.cmux.dev`,
    /// behind the authenticating gateway, scripts/cmux-next/cloud-dev-stack/gateway). HTTPS only. Dev
    /// bundles only ([`is_dev_bundle`]); its other origins are the development deployment's unless
    /// its client-config names others.
    Tailnet(String),
}

impl Environment {
    pub fn parse(value: &str) -> Result<Self, String> {
        let value = value.trim();
        if value.contains("://") {
            return Self::from_origin(value);
        }
        if value.eq_ignore_ascii_case("local") {
            return Ok(Self::Local);
        }
        if value.eq_ignore_ascii_case("dev") || value.eq_ignore_ascii_case("development") {
            return Ok(Self::Dev);
        }
        if value.eq_ignore_ascii_case("staging") {
            return Ok(Self::Staging);
        }
        if value.eq_ignore_ascii_case("prod") || value.eq_ignore_ascii_case("production") {
            return Ok(Self::Prod);
        }
        if let Some(number) = value
            .get(..8)
            .filter(|prefix| prefix.eq_ignore_ascii_case("preview-"))
            .and_then(|_| value.get(8..))
        {
            return Self::parse_preview_number(number, Some(value));
        }
        Err(format!("unknown cloud environment: {value}"))
    }

    fn parse_preview_number(number: &str, original: Option<&str>) -> Result<Self, String> {
        let invalid = || match original {
            Some(value) => format!("invalid preview environment: {value}"),
            None => format!("invalid preview environment: preview-{number}"),
        };
        if number.is_empty() || !number.bytes().all(|byte| byte.is_ascii_digit()) {
            return Err(invalid());
        }
        let number = number.parse::<u32>().map_err(|_| invalid())?;
        if number == 0 {
            return Err("preview number must be greater than zero".into());
        }
        Ok(Self::Preview(number))
    }

    /// Accept only declared API deployments or explicit HTTP loopback.
    fn from_origin(value: &str) -> Result<Self, String> {
        match value {
            DEVELOPMENT_API => return Ok(Self::Dev),
            STAGING_API => return Ok(Self::Staging),
            PRODUCTION_API => return Ok(Self::Prod),
            "http://localhost:8787" => return Ok(Self::Local),
            _ => {}
        }
        let (url, origin) = client_config::parse_bare_origin(value)?;
        Self::from_parsed_origin(&url, origin, value)
    }

    fn from_parsed_origin(url: &url::Url, origin: String, value: &str) -> Result<Self, String> {
        match origin.as_str() {
            DEVELOPMENT_API => Ok(Self::Dev),
            STAGING_API => Ok(Self::Staging),
            PRODUCTION_API => Ok(Self::Prod),
            "http://localhost:8787" => Ok(Self::Local),
            _ if client_config::is_loopback_url(url) => Ok(Self::LocalOrigin(origin)),
            _ if client_config::is_tailnet_url(url) || client_config::is_public_stack_url(url) => {
                Ok(Self::Tailnet(origin))
            }
            _ => {
                if url.scheme() == "https"
                    && url.port().is_none()
                    && let Some(number) = url
                        .host_str()
                        .and_then(|host| host.strip_prefix("cmux-api-preview-"))
                        .and_then(|tail| tail.strip_suffix(".debussy.workers.dev"))
                {
                    Self::parse_preview_number(number, None)
                } else {
                    Err(format!("cloud backend origin is not allowlisted: {value}"))
                }
            }
        }
    }

    pub fn name(&self) -> String {
        match self {
            Self::Local => "local".into(),
            Self::LocalOrigin(origin) | Self::Tailnet(origin) => origin.clone(),
            Self::Dev => "dev".into(),
            Self::Preview(number) => format!("preview-{number}"),
            Self::Staging => "staging".into(),
            Self::Prod => "prod".into(),
        }
    }

    pub fn configuration(&self) -> Configuration {
        let deployment = match self {
            Self::Local | Self::LocalOrigin(_) => LOCAL_DEPLOYMENT,
            Self::Dev | Self::Preview(_) | Self::Tailnet(_) => DEVELOPMENT_DEPLOYMENT,
            Self::Staging => STAGING_DEPLOYMENT,
            Self::Prod => PRODUCTION_DEPLOYMENT,
        };
        let api_origin = match self {
            Self::LocalOrigin(origin) | Self::Tailnet(origin) => origin.clone(),
            Self::Preview(number) => {
                format!("https://cmux-api-preview-{number}.debussy.workers.dev")
            }
            _ => deployment.api_origin.into(),
        };
        Configuration {
            name: self.name(),
            api_origin,
            auth_web_origin: deployment.auth_web_origin.into(),
            vm_origin: deployment.vm_origin.into(),
            platform_origin: deployment.platform_origin.into(),
            mobile_origin: deployment.mobile_origin.into(),
            device_hub_origin: deployment.device_hub_origin.into(),
            share_room_origin: deployment.share_origin.into(),
            // Previews use the development room, whose install-token issuer
            // remains the development API.
            share_api_origin: deployment.api_origin.into(),
            stack_origin: STACK_ORIGIN.into(),
            stack_project_id: deployment.stack_project_id.into(),
            stack_client_key: deployment.stack_client_key.into(),
        }
    }
}

pub const DEVELOPMENT_API: &str = "https://cmux-api-development.debussy.workers.dev";
pub const STAGING_API: &str = "https://cloud-api-staging.cmux.dev";
pub const PRODUCTION_API: &str = "https://cloud-api.cmux.dev";
pub const DEVELOPMENT_PLATFORM: &str = "https://cmux-platform-development.debussy.workers.dev";
pub const STAGING_PLATFORM: &str = "https://cmux-platform-staging.debussy.workers.dev";
pub const PRODUCTION_PLATFORM: &str = "https://cmux-platform-production.debussy.workers.dev";
/// Each platform deployment's short chat share host (cmux-platform `SHARE_PAGE_ORIGIN`, a custom domain of
/// the same Worker): links made there and on the platform origin are the same deployment's.
pub const DEVELOPMENT_SHARE: &str = "https://share-dev.cmux.dev";
pub const STAGING_SHARE: &str = "https://share-staging.cmux.dev";
pub const PRODUCTION_SHARE: &str = "https://share.cmux.dev";
pub const STACK_ORIGIN: &str = "https://api.stack-auth.com";
pub const DEVELOPMENT_STACK_PROJECT: &str = "454ecd03-1db2-4050-845e-4ce5b0cd9895";
pub const DEVELOPMENT_STACK_CLIENT_KEY: &str = "pck_xb63160bwe9699vtxfzfj6emmxpafg5mkjrtp6ehzxv5g";
pub const PRODUCTION_STACK_PROJECT: &str = "9790718f-14cd-4f7e-824d-eaf527a82b82";

/// A static deployment row. Preview changes only the API origin of development.
#[derive(Clone, Copy, Debug)]
pub struct Deployment {
    pub api_origin: &'static str,
    pub auth_web_origin: &'static str,
    pub vm_origin: &'static str,
    pub platform_origin: &'static str,
    /// The chat share room: the platform deployment's short share host, so links read `share.cmux.dev/g/...`.
    pub share_origin: &'static str,
    pub mobile_origin: &'static str,
    pub device_hub_origin: &'static str,
    pub stack_project_id: &'static str,
    pub stack_client_key: &'static str,
}

pub const DEVELOPMENT_DEPLOYMENT: Deployment = Deployment {
    api_origin: DEVELOPMENT_API,
    auth_web_origin: "https://cmux-staging.vercel.app",
    vm_origin: "https://vm-staging.cmux.dev",
    platform_origin: DEVELOPMENT_PLATFORM,
    share_origin: DEVELOPMENT_SHARE,
    mobile_origin: "https://cmux-mobile-api-dev.debussy.workers.dev",
    device_hub_origin: "https://cmux-device-hub-dev.debussy.workers.dev",
    stack_project_id: DEVELOPMENT_STACK_PROJECT,
    stack_client_key: DEVELOPMENT_STACK_CLIENT_KEY,
};
pub const STAGING_DEPLOYMENT: Deployment = Deployment {
    api_origin: STAGING_API,
    platform_origin: STAGING_PLATFORM,
    share_origin: STAGING_SHARE,
    ..DEVELOPMENT_DEPLOYMENT
};
pub const PRODUCTION_DEPLOYMENT: Deployment = Deployment {
    api_origin: PRODUCTION_API,
    auth_web_origin: "https://cmux.com",
    vm_origin: "https://vm.cmux.dev",
    platform_origin: PRODUCTION_PLATFORM,
    share_origin: PRODUCTION_SHARE,
    mobile_origin: "https://mobile-api.cmux.dev",
    device_hub_origin: "https://cmux-device-hub.debussy.workers.dev",
    stack_project_id: PRODUCTION_STACK_PROJECT,
    stack_client_key: "",
};
/// Local worker ports used by the NEXT Cloud development stack. Mobile and
/// device hub have no local unified launcher yet; each gets a separate port.
pub const LOCAL_DEPLOYMENT: Deployment = Deployment {
    api_origin: "http://localhost:8787",
    auth_web_origin: "http://localhost:3777",
    vm_origin: "http://localhost:8789",
    platform_origin: "http://localhost:8788",
    share_origin: "http://localhost:8788",
    mobile_origin: "http://localhost:8790",
    device_hub_origin: "http://localhost:8791",
    ..DEVELOPMENT_DEPLOYMENT
};

/// Whether `value` is an address of a development or staging backend: an environment
/// [`Environment::parse`] accepts by its address, other than production, or the machine or platform
/// service of the development and staging deployments. An address not known here is not one, so a
/// new production address needs no entry anywhere to be left alone.
pub fn is_development_or_staging_origin(value: &str) -> bool {
    if value == DEVELOPMENT_API
        || value == STAGING_API
        || value == "http://localhost:8787"
        || value == DEVELOPMENT_DEPLOYMENT.vm_origin
        || value == DEVELOPMENT_PLATFORM
        || value == STAGING_DEPLOYMENT.vm_origin
        || value == STAGING_PLATFORM
    {
        return true;
    }
    if value == PRODUCTION_API {
        return false;
    }
    let Ok((url, origin)) = client_config::parse_bare_origin(value) else {
        return false;
    };
    let service = [DEVELOPMENT_DEPLOYMENT, STAGING_DEPLOYMENT].iter().any(|deployment| {
        [deployment.vm_origin, deployment.platform_origin].contains(&origin.as_str())
    });
    service
        || Environment::from_parsed_origin(&url, origin, value)
            .is_ok_and(|environment| environment != Environment::Prod)
}

/// All non-secret origins and Stack project credentials for one environment.
#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub struct Configuration {
    pub name: String,
    pub api_origin: String,
    pub auth_web_origin: String,
    pub vm_origin: String,
    pub platform_origin: String,
    pub mobile_origin: String,
    pub device_hub_origin: String,
    pub share_room_origin: String,
    pub share_api_origin: String,
    pub stack_origin: String,
    pub stack_project_id: String,
    pub stack_client_key: String,
}

/// Resolved state returned by `cloud env get|set` and the Swift bridge.
#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct Selection {
    #[serde(flatten)]
    pub configuration: Configuration,
    pub bundle_id: String,
    pub mutable: bool,
    pub auth_namespace: String,
    /// Rust's complete auth token/defaults storage suffix. None preserves the
    /// original production service; signed DEV retains its old Stack suffix.
    pub auth_storage_namespace: Option<String>,
    /// Untouched default: keep existing sign-in and pairing storage on update.
    pub legacy_storage: bool,
    pub state_path: String,
    #[serde(default)]
    pub config_source: ConfigSource,
    #[serde(default)]
    pub client_config_version: Option<u32>,
    #[serde(default)]
    pub capabilities: serde_json::Value,
    #[serde(default)]
    pub image_channel: Option<String>,
    /// Where this launch's backend came from when it is not the bundle's own choice: `launch`
    /// (`--cloud-backend` or `CMUX_NEXT_CLOUD_BACKEND`/`CMUX_NEXT_CLOUD_ENV`) or `tag_file` (the dev
    /// build's [`BACKEND_FILE`]). None: the persisted picker choice or the bundle's default.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub backend_override: Option<String>,
}

impl Deref for Selection {
    type Target = Configuration;
    fn deref(&self) -> &Self::Target {
        &self.configuration
    }
}

/// Reads and atomically updates one bundle's selected environment.
/// This is the sole resolver for the per-bundle Cloud selection state root.
pub struct Resolver {
    bundle_id: String,
    home: PathBuf,
    /// The launch's state root's run segment ([`state_root::run_segment`]), when it has one.
    run: Option<String>,
}

impl Resolver {
    /// The resolver of `bundle_id` for `home`, or for this process's state root
    /// ([`STATE_ROOT_ENV`]) when it has one.
    pub fn new(bundle_id: &str, home: &Path) -> Result<Self, String> {
        Self::with_state_root(bundle_id, home, state_root_from_env().as_deref())
    }

    /// The resolver of `bundle_id` for `home`; with `state_root`, the root stands for the home and
    /// every selection's sign-in namespace carries the root's run segment.
    pub fn with_state_root(
        bundle_id: &str,
        home: &Path,
        state_root: Option<&Path>,
    ) -> Result<Self, String> {
        validate_bundle_id(bundle_id)?;
        let home = state_root.unwrap_or(home);
        if !home.is_absolute() {
            return Err("home path must be absolute".into());
        }
        move_from_classic(home, bundle_id);
        Ok(Self {
            bundle_id: bundle_id.into(),
            home: home.to_path_buf(),
            run: state_root.map(run_segment),
        })
    }

    /// This launch's backend, in order: `seed` (the launch's `--cloud-backend`, else its
    /// `CMUX_NEXT_CLOUD_BACKEND`/`CMUX_NEXT_CLOUD_ENV`), then a dev build's [`BACKEND_FILE`], then the
    /// persisted picker choice, then the bundle's default.
    pub fn resolve(&self, seed: Option<&str>) -> Result<Selection, String> {
        self.resolve_from(seed, true)
    }

    /// The picker's own choice (`cloud env get --persisted`): no launch seed and no tag file.
    pub fn resolve_persisted(&self) -> Result<Selection, String> {
        self.resolve_from(None, false)
    }

    /// The dev build's [`BACKEND_FILE`] value, when there is one. A release, RC or NIGHTLY bundle
    /// never reads it. Unreadable or malformed fails closed: the launch says why instead of
    /// silently using another backend.
    pub fn tag_backend(&self) -> Result<Option<String>, String> {
        if !self.dev_build() {
            return Ok(None);
        }
        let path = self.backend_path();
        let text = match fs::read_to_string(&path) {
            Ok(text) => text,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(None),
            Err(error) => return Err(format!("read {}: {error}", path.display())),
        };
        let file: BackendFile = serde_json::from_str(&text)
            .map_err(|error| format!("invalid {}: {error}", path.display()))?;
        let backend = file.backend.trim();
        Ok((!backend.is_empty()).then(|| backend.to_owned()))
    }

    /// `<bundle folder>/backend.json`, the dev build's own backend ([`BACKEND_FILE`]).
    pub fn backend_path(&self) -> PathBuf {
        bundle_folder(&self.home, &self.bundle_id).join(BACKEND_FILE)
    }

    fn resolve_from(&self, seed: Option<&str>, tag_file: bool) -> Result<Selection, String> {
        // Release, RC and NIGHTLY are production artifacts. Their launch
        // environment may contain values left over from a developer shell or
        // a CI runner, and their command line can be edited by the caller.
        // Neither can select a different auth origin. Resolve production
        // before consulting any launch or tag override so sign-in always goes
        // to cmux.com and the production Stack project.
        if !self.mutable() {
            return self.selection(Environment::Prod, 0);
        }
        // Launch overrides are authoritative for this launch only. Never
        // overwrite a persisted picker choice.
        if let Some(seed) = seed.filter(|value| !value.trim().is_empty()) {
            return self.override_selection(seed, "launch");
        }
        if tag_file && let Some(backend) = self.tag_backend()? {
            return self.override_selection(&backend, "tag_file");
        }
        let path = self.state_path();
        let persisted = match fs::read_to_string(&path) {
            Ok(text) => Some(serde_json::from_str::<Persisted>(&text).map_err(|error| {
                format!("invalid cloud environment state {}: {error}", path.display())
            })?),
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => None,
            Err(error) => return Err(format!("read {}: {error}", path.display())),
        };
        if let Some(persisted) = persisted {
            let environment = Environment::parse(&persisted.name)?;
            // #35133 wrote the first default state with a generated revision
            // and no marker. Preserve that user's existing credentials. New
            // explicit sets carry `explicit: true`, so switching back to a
            // default never silently adopts legacy storage.
            let legacy_seed = persisted.explicit != Some(true);
            return self.selection_with_legacy(
                environment,
                persisted.revision.unwrap_or(0),
                Some(legacy_seed),
            );
        }
        let environment = self.default_environment();
        let revision = if environment == self.default_environment() { 0 } else { next_revision() };
        match self.persist_new(&environment, revision) {
            Ok(()) => self.selection(environment, revision),
            Err(error) if error.starts_with("state already exists:") => {
                // Another process won the first-launch race. Never overwrite
                // its choice; return the winner's state.
                let text = fs::read_to_string(&path)
                    .map_err(|read| format!("read {}: {read}", path.display()))?;
                let winner: Persisted = serde_json::from_str(&text).map_err(|parse| {
                    format!("invalid cloud environment state {}: {parse}", path.display())
                })?;
                let environment = Environment::parse(&winner.name)?;
                self.selection_with_legacy(
                    environment,
                    winner.revision.unwrap_or(0),
                    Some(winner.explicit != Some(true)),
                )
            }
            Err(error) => Err(error),
        }
    }

    pub fn set(&self, environment: Environment) -> Result<Selection, String> {
        // Validate even enum values constructed directly by another crate.
        Environment::parse(&environment.configuration().api_origin)?;
        self.check_bundle_may_use(&environment)?;
        if !self.mutable() {
            return Err(format!(
                "cloud environment is fixed to prod for bundle {}",
                self.bundle_id
            ));
        }
        // An explicit set is also the recovery path for invalid persisted
        // JSON. Unreadable state still fails; never hide permissions/I/O errors.
        let path = self.state_path();
        match fs::read_to_string(&path) {
            Ok(text) => {
                if let Ok(current) = serde_json::from_str::<Persisted>(&text)
                    && Environment::parse(&current.name).ok().as_ref() == Some(&environment)
                {
                    return self.selection_with_legacy(
                        environment,
                        current.revision.unwrap_or(0),
                        Some(current.explicit != Some(true)),
                    );
                }
            }
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
            Err(error) => return Err(format!("read {}: {error}", path.display())),
        }
        let revision = next_revision();
        self.persist_replace(&environment, revision)?;
        self.selection(environment, revision)
    }

    /// Fetch and validate the backend's client configuration, falling back
    /// to a validated per-backend cache on transport/server errors.
    #[cfg(feature = "fetch")]
    pub async fn client_config(&self, selection: Selection) -> Result<Selection, String> {
        client_config::resolve(self, selection).await
    }

    /// `cloud env check-create`: the preflight the app runs before every Cloud create, on its path. The
    /// backend's client-config is read only when a field needs an advertised capability
    /// (ADVANCED_CREATE_FIELDS): a plain create (a chat's machine) needs none, so it answers with no
    /// network round trip, where the fetch cost a person's create one more round trip (up to its 5 s
    /// timeout on a slow link) before the create was sent.
    #[cfg(feature = "fetch")]
    pub async fn check_create(
        &self,
        selection: Selection,
        params: &serde_json::Value,
    ) -> Result<Selection, String> {
        if !client_config::create_needs_capabilities(params)? {
            return Ok(selection);
        }
        let selection = client_config::resolve(self, selection).await?;
        check_create_capabilities(&selection, params)?;
        Ok(selection)
    }

    /// A launch's read, with no network I/O when it can: the validated cache, else a known
    /// deployment's built-in configuration (what an unreachable or config-less backend gives
    /// anyway); only a custom origin with no cache is fetched. The app refreshes the cache after
    /// its window is up, so a changed backend config applies at the next launch.
    #[cfg(feature = "fetch")]
    pub async fn client_config_cache_first(
        &self,
        mut selection: Selection,
    ) -> Result<Selection, String> {
        if client_config::apply_without_fetch(self, &mut selection) {
            Ok(selection)
        } else {
            client_config::resolve(self, selection).await
        }
    }

    /// The cache-first launch answer, or None when the existing HTTP path must run.
    /// This performs only local I/O; callers must run it off their UI thread.
    pub fn client_config_local(&self, selection: Selection) -> Option<Selection> {
        client_config::without_fetch(self, selection)
    }

    /// The macOS app's launch read in its own process (cmux-daemon-launch-core's
    /// `cloud_environment_launch_read` op): the selection `cloud env get --cache-first` gives
    /// for this seed ([`launch_seed`]), with no network I/O and no child process. `Ok(None)`:
    /// only a fetch answers (a custom origin with no cache), which the app leaves to the CLI.
    ///
    /// CMUX-571 (goal next-launch-instant): the app spawned the bundled CLI for this and
    /// waited for it before its launch work; a fresh copy's first CLI run took 662 ms (17 ms warm).
    pub fn launch_read(&self, seed: Option<&str>) -> Result<Option<Selection>, String> {
        Ok(client_config::without_fetch(self, self.resolve(seed)?))
    }

    /// Applies a previously fetched, validated client-config cache without
    /// performing network I/O. Daemon consumers use this after CLI bootstrap.
    pub fn cached_client_config(&self, selection: Selection) -> Result<Option<Selection>, String> {
        client_config::cached(self, selection)
    }

    pub fn state_path(&self) -> PathBuf {
        bundle_folder(&self.home, &self.bundle_id).join(STATE_FILE)
    }

    pub fn bundle_id(&self) -> &str {
        &self.bundle_id
    }
    /// A local dev build (`com.cmuxterm.app.debug`, a tagged `com.cmuxterm.app.debug.<tag>`): the
    /// only bundles that read [`BACKEND_FILE`] or accept a [`Environment::Tailnet`] backend.
    pub fn dev_build(&self) -> bool {
        is_dev_bundle(&self.bundle_id)
    }

    fn override_selection(&self, value: &str, source: &str) -> Result<Selection, String> {
        let environment = Environment::parse(value)?;
        self.check_bundle_may_use(&environment)?;
        let mut selection = self.selection(environment, 0)?;
        // An explicit override must never adopt a previous default's
        // credentials or pairing, even when it spells the default backend.
        selection.legacy_storage = false;
        selection.auth_storage_namespace = Some(selection.auth_namespace.clone());
        selection.backend_override = Some(source.into());
        Ok(selection)
    }

    /// Release, RC and NIGHTLY never take a loopback origin; only a dev build takes a tailnet one.
    fn check_bundle_may_use(&self, environment: &Environment) -> Result<(), String> {
        let allowed = match environment {
            Environment::LocalOrigin(_) => self.mutable(),
            Environment::Tailnet(_) => self.dev_build(),
            _ => true,
        };
        if allowed {
            Ok(())
        } else {
            Err(format!(
                "cloud environment origin is not allowlisted for bundle {}",
                self.bundle_id
            ))
        }
    }
    pub fn mutable(&self) -> bool {
        is_mutable_bundle(&self.bundle_id)
    }

    fn default_environment(&self) -> Environment {
        if self.mutable() && self.bundle_id != NIGHTLY_BUNDLE {
            Environment::Dev
        } else {
            Environment::Prod
        }
    }

    fn selection(&self, environment: Environment, revision: u64) -> Result<Selection, String> {
        self.selection_with_legacy(environment, revision, None)
    }

    fn selection_with_legacy(
        &self,
        environment: Environment,
        revision: u64,
        legacy_hint: Option<bool>,
    ) -> Result<Selection, String> {
        let configuration = environment.configuration();
        Environment::parse(&configuration.api_origin)?;
        // Every selection, including one read back from the state file (a plain
        // file anyone can write), passes the bundle check that set() and the
        // launch overrides use: NIGHTLY never takes a tailnet backend from it.
        self.check_bundle_may_use(&environment)?;
        // These are the only historical defaults with known credential and
        // pairing destinations. Debug/tagged bundles allowed arbitrary old
        // overrides, so they cannot safely adopt unscoped previous state.
        let legacy_storage = legacy_hint.unwrap_or(revision == 0)
            && match self.bundle_id.as_str() {
                "com.cmuxterm.app.debug.next" => environment == Environment::Dev,
                // Shipped NEXT Nightly is `com.cmuxterm.app.nightly`; its session
                // was in `<bundle>.auth` before runtime selection (2026-11-05).
                "com.cmuxterm.app"
                | "com.cmuxterm.app.rc"
                | SHIPPED_NIGHTLY_BUNDLE
                | NIGHTLY_BUNDLE => environment == Environment::Prod,
                bundle if bundle.starts_with("com.cmuxterm.app.rc.") => {
                    environment == Environment::Prod
                }
                _ => false,
            };
        let mut auth_namespace = String::with_capacity(
            configuration.api_origin.len().saturating_mul(2)
                + 21
                + self.run.as_ref().map_or(0, |run| run.len() + 1),
        );
        push_namespace(&mut auth_namespace, &configuration.api_origin);
        auth_namespace.push('-');
        let _ = std::fmt::Write::write_fmt(&mut auth_namespace, format_args!("{revision}"));
        // A state root's run signs in on its own: never the account's earlier, unscoped storage.
        let legacy_storage = legacy_storage && self.run.is_none();
        if let Some(run) = &self.run {
            state_root::push_scoped_namespace(&mut auth_namespace, run);
        }
        let auth_storage_namespace = if legacy_storage {
            (self.bundle_id == "com.cmuxterm.app.debug.next")
                .then(|| configuration.stack_project_id.clone())
        } else {
            Some(auth_namespace.clone())
        };
        Ok(Selection {
            legacy_storage,
            auth_namespace,
            auth_storage_namespace,
            configuration,
            bundle_id: self.bundle_id.clone(),
            mutable: self.mutable(),
            state_path: self.state_path().display().to_string(),
            config_source: ConfigSource::KnownOriginFallback,
            client_config_version: None,
            // Compatibility fallback has no capability declaration. Any
            // advanced create field therefore fails closed until the backend
            // publishes its current support through `/v1/client-config`.
            // The compatibility table supplies origins only. Until the backend
            // publishes `/v1/client-config`, every capability-dependent create
            // option fails closed rather than being silently discarded.
            capabilities: serde_json::json!({"machine_create": {"size": true, "name": true}}),
            image_channel: None,
            backend_override: None,
        })
    }

    fn persist_new(&self, environment: &Environment, revision: u64) -> Result<(), String> {
        let path = self.state_path();
        let parent =
            path.parent().ok_or_else(|| "cloud environment state has no parent".to_string())?;
        fs::create_dir_all(parent)
            .map_err(|error| format!("create {}: {error}", parent.display()))?;
        let tmp = temp_path(parent);
        let body = serde_json::to_vec(&Persisted {
            name: environment.name(),
            revision: Some(revision),
            explicit: Some(false),
        })
        .map_err(|error| error.to_string())?;
        let mut options = OpenOptions::new();
        options.write(true).create_new(true);
        #[cfg(unix)]
        options.mode(0o600);
        let mut file =
            options.open(&tmp).map_err(|error| format!("create {}: {error}", tmp.display()))?;
        let result = (|| {
            file.write_all(&body).map_err(|error| format!("write {}: {error}", tmp.display()))?;
            file.sync_all().map_err(|error| format!("sync {}: {error}", tmp.display()))?;
            drop(file);
            fs::hard_link(&tmp, &path).map_err(|error| {
                if error.kind() == std::io::ErrorKind::AlreadyExists {
                    "state already exists: another resolver won".to_string()
                } else {
                    format!("publish {}: {error}", path.display())
                }
            })?;
            sync_directory(parent)
        })();
        let _ = fs::remove_file(&tmp);
        result
    }

    fn persist_replace(&self, environment: &Environment, revision: u64) -> Result<(), String> {
        let path = self.state_path();
        let parent =
            path.parent().ok_or_else(|| "cloud environment state has no parent".to_string())?;
        fs::create_dir_all(parent)
            .map_err(|error| format!("create {}: {error}", parent.display()))?;
        let tmp = temp_path(parent);
        let body = serde_json::to_vec(&Persisted {
            name: environment.name(),
            revision: Some(revision),
            explicit: Some(true),
        })
        .map_err(|error| error.to_string())?;
        let mut options = OpenOptions::new();
        options.write(true).create_new(true);
        #[cfg(unix)]
        options.mode(0o600);
        let mut file =
            options.open(&tmp).map_err(|error| format!("create {}: {error}", tmp.display()))?;
        let result = (|| {
            file.write_all(&body).map_err(|error| format!("write {}: {error}", tmp.display()))?;
            file.sync_all().map_err(|error| format!("sync {}: {error}", tmp.display()))?;
            drop(file);
            fs::rename(&tmp, &path)
                .map_err(|error| format!("replace {}: {error}", path.display()))?;
            sync_directory(parent)
        })();
        let _ = fs::remove_file(&tmp);
        result
    }
}

pub(crate) fn hex_nibble(nibble: u8) -> char {
    let byte = if nibble < 10 { b'0' + nibble } else { b'a' + (nibble - 10) };
    byte as char
}

pub(crate) fn push_namespace(out: &mut String, origin: &str) {
    out.reserve(origin.len().saturating_mul(2));
    for byte in origin.bytes() {
        out.push(hex_nibble(byte >> 4));
        out.push(hex_nibble(byte & 0x0f));
    }
}

/// Deterministic, path-safe and collision-free for canonical origins.
#[cfg(test)]
fn namespace(origin: &str) -> String {
    let mut out = String::with_capacity(origin.len().saturating_mul(2));
    push_namespace(&mut out, origin);
    out
}

fn sync_directory(path: &Path) -> Result<(), String> {
    #[cfg(unix)]
    fs::File::open(path)
        .and_then(|directory| directory.sync_all())
        .map_err(|error| format!("sync {}: {error}", path.display()))?;
    #[cfg(not(unix))]
    let _ = path;
    Ok(())
}

#[derive(Deserialize)]
struct BackendFile {
    backend: String,
}

#[derive(Deserialize, Serialize)]
struct Persisted {
    name: String,
    #[serde(default)]
    revision: Option<u64>,
    /// Missing means the pre-marker state format from #35133. Such a state
    /// may be the first-launch default and is retained for continuity.
    #[serde(default)]
    explicit: Option<bool>,
}

static REVISION: AtomicU64 = AtomicU64::new(1);

fn next_revision() -> u64 {
    let clock = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| u64::try_from(d.as_nanos()).unwrap_or(u64::MAX))
        .unwrap_or(0);
    clock.wrapping_add(REVISION.fetch_add(1, Ordering::Relaxed))
}

/// The backend a launch's arguments name (`--cloud-backend VALUE` or `--cloud-backend=VALUE`),
/// checked by [`Environment::parse`]: none when they name none, an error for a duplicate, an
/// empty or a missing value.
pub fn launch_backend(args: &[String]) -> Result<Option<String>, String> {
    let mut found = None;
    let mut args = args.iter();
    while let Some(arg) = args.next() {
        let value = if let Some(value) = arg.strip_prefix("--cloud-backend=") {
            if value.is_empty() {
                return Err("duplicate or empty --cloud-backend".into());
            }
            value
        } else if arg == "--cloud-backend" {
            let value = args.next().ok_or("--cloud-backend requires a value")?;
            if value.is_empty() || value.starts_with('-') {
                return Err("duplicate or empty --cloud-backend".into());
            }
            value.as_str()
        } else {
            continue;
        };
        if found.is_some() {
            return Err("duplicate or empty --cloud-backend".into());
        }
        found = Some(value.to_owned());
    }
    if let Some(value) = &found {
        Environment::parse(value)?;
    }
    Ok(found)
}

/// The seed of a launch's read (`cloud env get --launch-args`): the launch arguments' backend,
/// else `CMUX_NEXT_CLOUD_BACKEND`, else `CMUX_NEXT_CLOUD_ENV` (`env` reads the variable).
pub fn launch_seed(
    args: &[String],
    env: impl Fn(&str) -> Option<String>,
) -> Result<Option<String>, String> {
    Ok(launch_backend(args)?
        .or_else(|| env("CMUX_NEXT_CLOUD_BACKEND"))
        .or_else(|| env("CMUX_NEXT_CLOUD_ENV")))
}

/// NEXT's own folder for one bundle, `~/Library/Application Support/cmux-next/<bundle id>`
/// (CmuxNext `NextSupport.bundleFolder`): the selection state, its client-config cache and the
/// app's other per-bundle Cloud and SSH state. Builds before kept these in classic cmux's
/// `cmux/<bundle id>` (cmuxterm-hq goals/next-store-out-of-classic.md), which classic cmux of the
/// same bundle id (NIGHTLY) also uses, so only NEXT's items move out of it ([`move_from_classic`]).
pub fn bundle_folder(home: &Path, bundle_id: &str) -> PathBuf {
    home.join("Library/Application Support/cmux-next").join(bundle_id)
}

/// Where builds before kept [`bundle_folder`]'s items: classic cmux's `cmux/<bundle id>`.
fn classic_bundle_folder(home: &Path, bundle_id: &str) -> PathBuf {
    home.join("Library/Application Support/cmux").join(bundle_id)
}

/// The items this crate keeps in [`bundle_folder`] that builds before kept in classic's folder.
const MOVED_ITEMS: [&str; 2] = [STATE_FILE, "client-config"];

/// Moves this crate's items from classic cmux's `cmux/<bundle id>` to [`bundle_folder`], once
/// each, and leaves a symlink at each old path for a daemon from before the move. The app moves
/// them (and its own items) at launch (CmuxNext `ClassicFolderItemsMove.moveBundleItems`); this
/// does the same for a CLI or daemon that runs first. Never over anything at the new path: an
/// item already there stays the one in use, and the old one is left where it is. A few `lstat`s
/// when there is nothing to move. Best effort: a failure leaves the old item, and the resolver
/// starts in the new place.
fn move_from_classic(home: &Path, bundle_id: &str) {
    let classic = classic_bundle_folder(home, bundle_id);
    let next = bundle_folder(home, bundle_id);
    for name in MOVED_ITEMS {
        let (old, new) = (classic.join(name), next.join(name));
        let Ok(kind) = fs::symlink_metadata(&old).map(|meta| meta.file_type()) else {
            continue;
        };
        if !(kind.is_file() || kind.is_dir()) || fs::symlink_metadata(&new).is_ok() {
            continue;
        }
        if create_private_dir(&next).is_err() {
            return;
        }
        let moved = if kind.is_dir() {
            // rename(2) of a folder never replaces one with files, nor a file.
            fs::rename(&old, &new).is_ok()
        } else {
            // A hard link is refused when anything is at `new`, which a plain rename of a file would replace.
            fs::hard_link(&old, &new).is_ok() && fs::remove_file(&old).is_ok()
        };
        if moved {
            link_back(&new, &old);
        }
    }
}

#[cfg(unix)]
fn link_back(new: &Path, old: &Path) {
    let _ = std::os::unix::fs::symlink(new, old);
}

#[cfg(not(unix))]
fn link_back(_new: &Path, _old: &Path) {}

fn create_private_dir(path: &Path) -> std::io::Result<()> {
    let mut builder = fs::DirBuilder::new();
    builder.recursive(true);
    #[cfg(unix)]
    std::os::unix::fs::DirBuilderExt::mode(&mut builder, 0o700);
    builder.create(path)
}

fn temp_path(parent: &Path) -> PathBuf {
    parent.join(format!(".{STATE_FILE}.{}.{}.tmp", std::process::id(), next_revision()))
}

fn is_mutable_bundle(bundle_id: &str) -> bool {
    bundle_id == NIGHTLY_BUNDLE
        || bundle_id == DEV_BUNDLE
        || bundle_id.starts_with("com.cmuxterm.app.debug.")
}

fn is_dev_bundle(bundle_id: &str) -> bool {
    bundle_id == DEV_BUNDLE || bundle_id.starts_with("com.cmuxterm.app.debug.")
}

fn validate_bundle_id(bundle_id: &str) -> Result<(), String> {
    if bundle_id.is_empty()
        || bundle_id == "."
        || bundle_id == ".."
        || bundle_id.contains('/')
        || bundle_id.contains('\\')
        || bundle_id.chars().any(char::is_control)
    {
        return Err("invalid bundle identifier".into());
    }
    Ok(())
}

#[cfg(test)]
#[path = "tests.rs"]
mod tests;
