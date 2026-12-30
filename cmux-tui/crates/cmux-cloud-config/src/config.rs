//! Which Cloud a build talks to: the app's `CloudConfiguration`, made from the runtime selection
//! the bundled CLI resolves (`cmux cloud env get`, cmux-cloud-environment).
//!
//! The selection is authoritative for every origin and the Stack project; the build adds only its
//! sign-in callback scheme (from the bundle id, the build kind and the bundle's `LSEnvironment`)
//! and the names of its token store, which [`from_selection`] derives here.

use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};

use crate::origin;

/// The signed NEXT DEV channel: a signed Release compile, not a Debug build.
pub const NEXT_DEV_BUNDLE_ID: &str = "com.cmuxterm.app.debug.next";
/// cmux NIGHTLY, whose session a signed NEXT DEV build on the NIGHTLY account adopts.
pub const NIGHTLY_BUNDLE_ID: &str = "com.cmuxterm.app.nightly";
/// cmux NEXT Stable, distributed as a separate app from NEXT Nightly.
pub const NEXT_STABLE_BUNDLE_ID: &str = "com.cmuxterm.app.nightly.cmux-next-stable";
/// cmux RC.
pub const RC_BUNDLE_ID: &str = "com.cmuxterm.app.rc";
/// cmux (the release channel).
pub const RELEASE_BUNDLE_ID: &str = "com.cmuxterm.app";
/// The Keychain access group every Team-signed channel with a provisioning profile carries after
/// its own (cmux.release / cmux.nightly / cmux.rc entitlements): the shared sign-in item lives there.
pub const SHARED_ACCESS_GROUP: &str = "7WLXT3NR37.com.cmuxterm.app.shared";
/// The channels signed with a Developer ID profile that grants [`SHARED_ACCESS_GROUP`]. Signed NEXT
/// DEV and NEXT Stable embed no profile (cmux.next-dev.entitlements), so their signature cannot
/// carry a Keychain access group: they are not here.
pub const SHARED_SESSION_BUNDLE_IDS: [&str; 3] =
    [RELEASE_BUNDLE_ID, NIGHTLY_BUNDLE_ID, RC_BUNDLE_ID];
/// The placeholder configuration's bundle id (`CloudConfiguration.unavailable`): a test or capture
/// composition root that builds services before the runtime bootstrap. Its token store is its own,
/// so it never restores a real bundle's credentials.
pub const UNAVAILABLE_BUNDLE_ID: &str = "com.cmuxterm.app.cloud-unavailable";
/// The cmux VM API (workers/cmux-vm): production's and staging's.
pub const PRODUCTION_VM_API: &str = "https://vm.cmux.dev";
pub const STAGING_VM_API: &str = "https://vm-staging.cmux.dev";

/// Where the build's Cloud is.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", content = "url", rename_all = "camelCase")]
pub enum Backend {
    /// A production selection.
    Production,
    /// A non-production selection, at its API origin.
    Development(String),
    /// A loopback origin: `scripts/reload.sh` local backend mode.
    LocalOnly(String),
}

/// The runtime selection's facts the configuration reads (the app's `CloudRuntimeSelection`, sent
/// camelCase; fields it does not read are ignored).
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Selection {
    pub name: String,
    pub api_origin: String,
    pub auth_web_origin: String,
    pub stack_origin: String,
    pub stack_project_id: String,
    pub stack_client_key: String,
    pub bundle_id: String,
    pub auth_namespace: String,
    #[serde(default)]
    pub auth_storage_namespace: Option<String>,
    pub legacy_storage: bool,
}

/// What [`from_selection`] reads.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Inputs {
    pub selection: Selection,
    /// The running bundle's id; the selection's when absent.
    #[serde(default)]
    pub bundle_id: Option<String>,
    /// The bundle's `LSEnvironment`; it wins over `process`.
    #[serde(default)]
    pub bundled: BTreeMap<String, String>,
    #[serde(default)]
    pub process: BTreeMap<String, String>,
    pub is_debug_build: bool,
}

/// One build's token store names.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct StorageNames {
    /// The Stack token Keychain service (`<bundle id>.auth`, scoped by the storage project).
    pub keychain_service: String,
    /// The file-fallback token store under the home folder: a scoped store in NEXT's own folder,
    /// `Library/Application Support/cmux-next/<bundle id>/<project>` (moved there once from classic
    /// cmux's `cmux/<bundle id>/<project>` by the app at launch, so nobody is signed out); an unscoped
    /// legacy default's in `Library/Application Support/cmux/<bundle id>`, the store classic cmux of
    /// the same bundle id writes too (one Keychain service, one session), so it stays.
    pub credentials_subpath: Vec<String>,
    /// The suffix of every `cmux.auth.*` defaults key (`<key>.<project>`), when scoped.
    pub defaults_key_suffix: Option<String>,
}

/// The store a build used for this legacy default before the namespaced store (#36384 read
/// `<bundle id>.auth.<namespace>`): a session signed in there is adopted once.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LegacyStore {
    pub keychain_service: String,
    pub credentials_subpath: Vec<String>,
}

/// The sign-in session the Team-signed production builds share, in [`SHARED_ACCESS_GROUP`].
///
/// A build that has one writes its OWN session there after a sign-in or a refresh (never one it
/// adopted) and removes it on its sign-out while the item still holds it. Signed out at launch, it
/// imports the item read-only, in memory: the session stays the writer's, so a sign-out in the
/// importer leaves it alive on the server and leaves the item, as the NIGHTLY adoption does. A
/// session of its own (its Keychain store, or its earlier namespaced store) always wins over it.
///
/// A launch with its own state root (`CMUX_NEXT_STATE_ROOT`, #50830) has none: it has its own
/// state and sign-in, so it neither imports the item another build wrote (#46910) nor writes it.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SharedSession {
    /// `com.cmuxterm.app.shared.auth.<stack project>`.
    pub keychain_service: String,
    /// [`SHARED_ACCESS_GROUP`]: every query on the item names it.
    pub access_group: String,
}

/// The shared session of a build: a non-Debug build of a channel in [`SHARED_SESSION_BUNDLE_IDS`]
/// on the production backend; none for every other (a development backend's accounts are its own,
/// and a build without the profile has no access group). [`from_selection`] also gives none to a
/// launch with its own state root (#50830): its sign-in is its own, never the item's (#46910).
pub fn shared_session(
    bundle_id: &str,
    is_debug_build: bool,
    production: bool,
    stack_project_id: &str,
) -> Option<SharedSession> {
    let shares = !is_debug_build
        && production
        && !stack_project_id.is_empty()
        && SHARED_SESSION_BUNDLE_IDS.contains(&bundle_id);
    shares.then(|| SharedSession {
        keychain_service: format!("com.cmuxterm.app.shared.auth.{stack_project_id}"),
        access_group: SHARED_ACCESS_GROUP.to_owned(),
    })
}

/// One build's Cloud.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Configuration {
    pub backend: Backend,
    pub api_base_url: String,
    /// Origin of the web sign-in pages (`handler/native-sign-in`).
    pub auth_web_origin: String,
    pub stack_base_url: String,
    pub stack_project_id: String,
    pub stack_publishable_client_key: String,
    pub is_production_auth: bool,
    pub callback_scheme: String,
    pub bundle_id: String,
    pub is_debug_build: bool,
    pub storage: StorageNames,
    pub namespaced_legacy_store: Option<LegacyStore>,
    /// Always `false`: no build takes a running NIGHTLY's session (signed NEXT DEV signs in on its own).
    /// Still serialized because the pinned app's decoder requires the key; remove it once the app no
    /// longer reads it (docs/ci/app-ffi-release.md, step A of cmux#43648).
    pub adopts_nightly_session: bool,
    /// The session Team-signed production builds share ([`shared_session`]); none for a launch
    /// with its own state root (#50830).
    pub shared_session: Option<SharedSession>,
}

/// The configuration of a build running `inputs.selection` (the app's `CloudConfiguration.from`).
pub fn from_selection(inputs: &Inputs) -> Configuration {
    let selection = &inputs.selection;
    let value = |key: &str| -> Option<&str> {
        let raw = inputs.bundled.get(key).or_else(|| inputs.process.get(key))?;
        let trimmed = raw.trim();
        (!trimmed.is_empty()).then_some(trimmed)
    };
    let bundle_id = inputs.bundle_id.clone().unwrap_or_else(|| selection.bundle_id.clone());
    // A shipped channel (release, RC, nightly) derives its scheme and ignores every override. A dev
    // bundle id is never shipped: built in the Release configuration (`reload.sh --release --tag`) it
    // still registers its own `cmux-dev-<tag>`, so it takes the scheme its bundle names, never one
    // inherited from the launching process.
    const CALLBACK_SCHEME: &str = "CMUX_AUTH_CALLBACK_SCHEME";
    let configured_scheme = if inputs.is_debug_build {
        value(CALLBACK_SCHEME)
    } else if is_dev_bundle(&bundle_id) {
        inputs.bundled.get(CALLBACK_SCHEME).map(String::as_str)
    } else {
        None
    };
    let callback_scheme =
        callback_scheme(configured_scheme, &bundle_id, value("CMUX_TAG"), inputs.is_debug_build);
    let production = selection.name == "prod";
    // A selected local backend (`name: local`, a loopback origin) is development, never `LocalOnly`:
    // the person chose it, so it is reachable (the app's CloudRuntimeSelectionTests before this move:
    // "a selected local backend is available"). `LocalOnly` is only the placeholder configuration's.
    Configuration {
        backend: if production {
            Backend::Production
        } else {
            Backend::Development(selection.api_origin.clone())
        },
        api_base_url: selection.api_origin.clone(),
        auth_web_origin: selection.auth_web_origin.clone(),
        stack_base_url: selection.stack_origin.clone(),
        stack_project_id: selection.stack_project_id.clone(),
        stack_publishable_client_key: selection.stack_client_key.clone(),
        is_production_auth: production,
        callback_scheme,
        storage: storage_names(Some(&bundle_id), Some(selection)),
        namespaced_legacy_store: namespaced_legacy_store(&bundle_id, selection),
        adopts_nightly_session: false,
        // A launch with its own state root (#50830) starts signed out and stays apart: it neither
        // imports nor writes the shared item (#46910), so another build's session never leaks in.
        shared_session: if has_state_root(&inputs.process) {
            None
        } else {
            shared_session(
                &bundle_id,
                inputs.is_debug_build,
                production,
                &selection.stack_project_id,
            )
        },
        bundle_id,
        is_debug_build: inputs.is_debug_build,
    }
}

/// The launch's state root variable (`cmux_cloud_environment::STATE_ROOT_ENV`, #50830).
pub const STATE_ROOT_ENV: &str = "CMUX_NEXT_STATE_ROOT";

/// Whether the launch runs with its own state root (#50830): [`STATE_ROOT_ENV`] holds an absolute
/// path. The same test as `cmux_cloud_environment::state_root` (trimmed, a leading `/`), kept here
/// so this pure crate does not link that one (its egress and socket crates) into the cmux vm CLI;
/// `the_state_root_test_matches_the_environment_crate` holds the two together.
pub fn has_state_root(process: &BTreeMap<String, String>) -> bool {
    process.get(STATE_ROOT_ENV).is_some_and(|value| value.trim().starts_with('/'))
}

/// The namespace that keeps a build's tokens apart: the selection's storage namespace for a legacy
/// default (signed NEXT DEV's staging project, so its first staging launch reads no production
/// token and primes no cached user), else the selection's own namespace. Without a selection only
/// the placeholder is scoped.
fn storage_project(bundle_id: Option<&str>, selection: Option<&Selection>) -> Option<String> {
    match selection {
        None => {
            (bundle_id == Some(UNAVAILABLE_BUNDLE_ID)).then(|| "bootstrap-unavailable".to_owned())
        }
        Some(selection) if selection.legacy_storage => selection.auth_storage_namespace.clone(),
        Some(selection) => Some(selection.auth_namespace.clone()),
    }
}

/// The token store folder of `bundle_id` for `project` ([`StorageNames::credentials_subpath`]).
fn credentials_subpath(bundle_id: Option<&str>, project: Option<&str>) -> Vec<String> {
    let folder = if project.is_some() { "cmux-next" } else { "cmux" };
    let mut subpath = vec![
        "Library".to_owned(),
        "Application Support".to_owned(),
        folder.to_owned(),
        bundle_id.unwrap_or("cmux").to_owned(),
    ];
    subpath.extend(project.map(str::to_owned));
    subpath
}

/// The token store names of `bundle_id` running `selection` (none: the placeholder configuration).
pub fn storage_names(bundle_id: Option<&str>, selection: Option<&Selection>) -> StorageNames {
    let bundle_id = bundle_id.filter(|id| !id.is_empty());
    let project = storage_project(bundle_id, selection);
    let service =
        bundle_id.map_or_else(|| "com.cmuxterm.app.auth".to_owned(), |id| format!("{id}.auth"));
    let subpath = credentials_subpath(bundle_id, project.as_deref());
    StorageNames {
        keychain_service: match &project {
            Some(project) if bundle_id.is_some() => format!("{service}.{project}"),
            _ => service,
        },
        credentials_subpath: subpath,
        defaults_key_suffix: project,
    }
}

/// The namespaced store an untouched legacy default used before #36384; none for every other
/// selection, whose own store is already namespaced or project-scoped.
fn namespaced_legacy_store(bundle_id: &str, selection: &Selection) -> Option<LegacyStore> {
    if !selection.legacy_storage
        || selection.auth_storage_namespace.is_some()
        || bundle_id.is_empty()
    {
        return None;
    }
    let subpath = credentials_subpath(Some(bundle_id), Some(&selection.auth_namespace));
    Some(LegacyStore {
        keychain_service: format!("{bundle_id}.auth.{}", selection.auth_namespace),
        credentials_subpath: subpath,
    })
}

const HEX_UPPER: &[u8; 16] = b"0123456789ABCDEF";

/// The hosted sign-in entry: `handler/native-sign-in` wraps Stack sign-in and returns to
/// `<scheme>://auth-callback` (with `cmux_auth_state` when a state is given) through
/// `handler/after-sign-in`. Each nested URL is one percent-encoded query value.
pub fn sign_in_url(auth_web_origin: &str, callback_scheme: &str, state: Option<&str>) -> String {
    let origin = auth_web_origin.trim_end_matches('/');
    let mut callback = String::with_capacity(
        callback_scheme
            .len()
            .saturating_add("://auth-callback".len())
            .saturating_add(state.map_or(0, |s| s.len().saturating_add(17))),
    );
    callback.push_str(callback_scheme);
    callback.push_str("://auth-callback");
    if let Some(state) = state {
        callback.push_str("?cmux_auth_state=");
        push_encoded_component(&mut callback, state);
    }
    let mut after = String::with_capacity(
        origin
            .len()
            .saturating_add("/handler/after-sign-in?native_app_return_to=".len())
            .saturating_add(callback.len())
            .saturating_add(16),
    );
    after.push_str(origin);
    after.push_str("/handler/after-sign-in?native_app_return_to=");
    push_encoded_component(&mut after, &callback);
    let mut out = String::with_capacity(
        origin
            .len()
            .saturating_add("/handler/native-sign-in?after_auth_return_to=".len())
            .saturating_add(after.len())
            .saturating_add(32),
    );
    out.push_str(origin);
    out.push_str("/handler/native-sign-in?after_auth_return_to=");
    push_encoded_component(&mut out, &after);
    out
}

fn push_encoded_component(out: &mut String, raw: &str) {
    for byte in raw.bytes() {
        if byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_' | b'.' | b'~') {
            out.push(char::from(byte));
        } else if let (Some(&hi), Some(&lo)) =
            (HEX_UPPER.get(usize::from(byte >> 4)), HEX_UPPER.get(usize::from(byte & 0x0f)))
        {
            out.push('%');
            out.push(char::from(hi));
            out.push(char::from(lo));
        }
    }
}

/// Percent-encodes everything but RFC 3986's unreserved characters.
pub fn encode_component(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    push_encoded_component(&mut out, raw);
    out
}

/// The cmux VM API for this build's Cloud: production's for production, staging's for a
/// development stack. There is no override: the app sends its Stack session only there.
pub fn vm_api_base_url(backend: &Backend) -> &'static str {
    match backend {
        Backend::Production => PRODUCTION_VM_API,
        Backend::Development(_) | Backend::LocalOnly(_) => STAGING_VM_API,
    }
}

/// The production backend's name on a sign-in screen.
pub const PRODUCTION_BACKEND_TITLE: &str = "cmux.com";

/// What a sign-in screen says it signs in to: the backend's name and, off production, where it is.
/// The app localizes `title` by `kind` (`cmux.com` is a name and stays as it is).
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct BackendLabel {
    /// `production`, `development` or `local`.
    pub kind: String,
    /// "cmux.com", "Development backend" or "Local backend".
    pub title: String,
    /// A development backend's host, or a local backend's `host:port`; none on production.
    pub detail: Option<String>,
}

/// The label of `backend` on the sign-in screens (Leo: "why is the stuff so weird to log in to dev
/// builds?"): production is cmux.com; a development backend names its host; a loopback one, selected
/// (`Development` at a loopback origin) or the placeholder's `LocalOnly`, is local and names `host:port`.
pub fn backend_label(backend: &Backend) -> BackendLabel {
    let label = |kind: &str, title: &str, detail: Option<String>| BackendLabel {
        kind: kind.to_owned(),
        title: title.to_owned(),
        detail,
    };
    match backend {
        Backend::Production => label("production", PRODUCTION_BACKEND_TITLE, None),
        Backend::Development(url) if !origin::is_loopback(url) => {
            label("development", "Development backend", origin::host(url))
        }
        Backend::Development(url) | Backend::LocalOnly(url) => {
            label("local", "Local backend", local_host_port(url))
        }
    }
}

/// `host:port` of a loopback origin (an IPv6 host in brackets); the host alone without a port.
fn local_host_port(url: &str) -> Option<String> {
    let parts = origin::parse_raw(url).filter(|parts| !parts.host.is_empty())?;
    let host = parts.host.to_ascii_lowercase();
    let port = parts.port.filter(|port| !port.is_empty());
    let bracketed = host.contains(':');
    Some(match (bracketed, port) {
        (true, Some(port)) => format!("[{host}]:{port}"),
        (true, None) => format!("[{host}]"),
        (false, Some(port)) => format!("{host}:{port}"),
        (false, None) => host,
    })
}

/// Whether `bundle_id` is a dev build's, in any build configuration.
fn is_dev_bundle(bundle_id: &str) -> bool {
    bundle_id == "com.cmuxterm.app.debug" || bundle_id.starts_with("com.cmuxterm.app.debug.")
}

/// The release channel's sign-in callback scheme.
/// The URL scheme a build registers and signs in through (its Info.plist `CMUX_AUTH_CALLBACK_SCHEME`): the
/// bundle's override when it can form `<scheme>://auth-callback` (a bad one trapped at sign-in), else NEXT
/// DEV's `cmux-next-dev`, a Debug build's `cmux-dev` (`cmux-dev-<tag>` when tagged), or the channel's own.
pub fn callback_scheme(
    configured: Option<&str>,
    bundle_id: &str,
    tag: Option<&str>,
    is_debug_build: bool,
) -> String {
    if let Some(scheme) = configured.map(str::trim).filter(|scheme| origin::is_valid_scheme(scheme))
    {
        return scheme.to_owned();
    }
    if bundle_id == NEXT_DEV_BUNDLE_ID {
        "cmux-next-dev".to_owned()
    } else if is_debug_build {
        let tag = tag.and_then(sanitized_scheme_tag);
        tag.map_or_else(|| "cmux-dev".to_owned(), |tag| format!("cmux-dev-{tag}"))
    } else {
        default_scheme(Some(bundle_id)).to_owned()
    }
}

pub fn default_scheme(bundle_id: Option<&str>) -> &'static str {
    match bundle_id {
        Some(NIGHTLY_BUNDLE_ID) => "cmux-nightly",
        Some(NEXT_STABLE_BUNDLE_ID) => "cmux-next-stable",
        Some("com.cmuxterm.app.rc") => "cmux-rc",
        _ => "cmux",
    }
}

/// `[a-z0-9]` runs joined by single hyphens, as the old app registered.
pub fn sanitized_scheme_tag(raw: &str) -> Option<String> {
    let mut result = String::with_capacity(raw.len());
    let mut pending_hyphen = false;
    if raw.is_ascii() {
        for &byte in raw.as_bytes() {
            let lower = byte.to_ascii_lowercase();
            if lower.is_ascii_lowercase() || lower.is_ascii_digit() {
                if pending_hyphen && !result.is_empty() {
                    result.push('-');
                }
                result.push(char::from(lower));
                pending_hyphen = false;
            } else {
                pending_hyphen = true;
            }
        }
    } else {
        for c in raw.to_lowercase().chars() {
            if c.is_ascii_lowercase() || c.is_ascii_digit() {
                if pending_hyphen && !result.is_empty() {
                    result.push('-');
                }
                result.push(c);
                pending_hyphen = false;
            } else {
                pending_hyphen = true;
            }
        }
    }
    (!result.is_empty()).then_some(result)
}

#[cfg(test)]
#[path = "config_tests.rs"]
mod tests;
