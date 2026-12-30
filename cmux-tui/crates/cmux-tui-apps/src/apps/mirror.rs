//! The install mirror: a pure reducer over per-app install records (V9).
//!
//! `UserDO`/`TeamDO` will own installs; until that record syncs down, the
//! daemon's supervisor owns this local mirror (`apps.json`). Every change is
//! an [`Op`] with an idempotency key; [`reduce`] validates it against the
//! invariants and returns the next mirror plus the effects the owner must run
//! in the same commit (clear storage, stop the host, refresh grants).
//!
//! Invariants:
//! 1. hidden implies installed;
//! 2. a record that is not installed has no grants, is not enabled and not
//!    hidden (uninstall clears enable, hide, grants and, as an effect,
//!    storage, in one commit);
//! 3. grants are a subset of the scopes the manifest requests;
//! 4. replaying an op with the same key changes nothing;
//! 5. the revision grows by one per changing commit and never otherwise.

use std::collections::{BTreeMap, BTreeSet, VecDeque};

use serde::{Deserialize, Serialize};

use cmux_app_manifest::ScopeClass;

/// Applied idempotency keys kept for replay detection.
pub const APPLIED_KEYS: usize = 512;

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum Tier {
    FirstParty,
    Verified,
    Unverified,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum Source {
    /// Installed for everyone by the deployment list.
    Default,
    /// Installed by the user.
    User,
    /// Shipped next to the daemon (sample apps), not installed by default.
    Bundled,
    /// A local development app (`local/…`).
    Local,
    /// Installed from a git repository at a pinned commit (`git_source.rs`).
    Git,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct HiddenAccess {
    pub cli: bool,
    pub mcp: bool,
    pub automations: bool,
}

impl Default for HiddenAccess {
    fn default() -> Self {
        Self { cli: true, mcp: true, automations: true }
    }
}

/// Who asked (OWNERSHIP-PRINCIPLES `origin`; absent on the wire = cli).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum Origin {
    User,
    #[default]
    Cli,
    Mcp,
    Script,
    Remote,
}

/// One app's install record.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Record {
    pub installed: bool,
    pub source: Source,
    pub enabled: bool,
    pub hidden: bool,
    #[serde(default)]
    pub hidden_access: HiddenAccess,
    pub sandboxed: bool,
    pub grants: BTreeSet<String>,
    /// The values the person set for the manifest's `settings` (Settings > Extensions); a key
    /// left out takes the manifest default. Validated against the manifest before it is stored.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub settings: BTreeMap<String, serde_json::Value>,
}

/// What the catalog knows about an app; the reducer needs it to apply tier rules.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Facts {
    pub tier: Tier,
    pub source: Source,
    /// `scopes` in the manifest (required).
    pub requested: BTreeSet<String>,
    /// `optionalScopes` in the manifest.
    pub optional: BTreeSet<String>,
}

impl Facts {
    fn allows(&self, scope: &str) -> bool {
        self.requested.contains(scope) || self.optional.contains(scope)
    }

    /// Whether an app of this tier may hold `scope` at all. Unverified apps
    /// never hold a restricted or server-only scope (scope-classes.json, the
    /// table the validator and the consent sheet use).
    fn tier_may_hold(&self, scope: &str) -> bool {
        self.tier != Tier::Unverified
            || cmux_app_manifest::scope_info(scope)
                .is_some_and(|info| info.class != ScopeClass::Restricted && !info.server_only)
    }

    /// Grants and sandbox at install time (plan section 10): first-party and
    /// Verified get their requested scopes; unverified starts sandboxed with
    /// its non-restricted read scopes only.
    pub fn install_defaults(&self) -> (BTreeSet<String>, bool) {
        // No tier gets an elevated scope at install or from the deployment
        // defaults; it needs an explicit user grant (the validator also keeps
        // elevated scopes out of `scopes`).
        let requested = self.requested.iter().filter(|s| !is_elevated(s));
        match self.tier {
            Tier::FirstParty | Tier::Verified => (requested.cloned().collect(), false),
            Tier::Unverified => (
                requested.filter(|s| is_read_scope(s) && self.tier_may_hold(s)).cloned().collect(),
                true,
            ),
        }
    }

    /// Whether a confirmed install grants `scope` when the app asks for it: never an elevated
    /// scope (its own confirmation sheet) or one the tier may never hold. The consent card lists
    /// only these (`apps.catalog.get` scope rows' `granted_on_install`), so the card and the
    /// grants agree.
    pub fn grants_on_install(&self, scope: &str) -> bool {
        !is_elevated(scope) && self.tier_may_hold(scope)
    }

    /// What the consent card showed, as one value: the tier and both scope lists (the card's
    /// rows and their `granted_on_install` follow from these). `apps.catalog.get` returns it, the
    /// card sends it back with the install, and the install refuses a different one
    /// ([`Reject::ScopesChanged`]): a local app's manifest may change between the card and
    /// the click, and the person must not grant a scope they never saw.
    pub fn scopes_digest(&self) -> String {
        use sha2::{Digest as _, Sha256};
        struct HashWriter(Sha256);
        impl std::io::Write for HashWriter {
            fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
                self.0.update(buf);
                Ok(buf.len())
            }
            fn flush(&mut self) -> std::io::Result<()> {
                Ok(())
            }
        }
        // Field order matches serde_json::Map's BTreeMap alphabetical key order.
        #[derive(Serialize)]
        struct Shown<'a> {
            #[serde(rename = "optionalScopes")]
            optional_scopes: &'a BTreeSet<String>,
            scopes: &'a BTreeSet<String>,
            tier: Tier,
        }
        let shown =
            Shown { optional_scopes: &self.optional, scopes: &self.requested, tier: self.tier };
        let mut writer = HashWriter(Sha256::new());
        let _ = serde_json::to_writer(&mut writer, &shown);
        super::hex_lower(&writer.0.finalize())
    }

    /// Whether one click installs the app (the App Store's Install with no sheet): only when the
    /// install grants read scopes alone and nothing past the tier defaults, the same grants and
    /// the same sandbox, for every tier. A write scope, a `net:` host or a read scope that turns
    /// an unverified app's sandbox off needs the native consent sheet, which lists it: no grant
    /// without disclosure (Lawrence, 2026-12-03).
    pub fn installs_in_one_click(&self) -> bool {
        let confirmed = self.confirmed_install(false);
        confirmed.0.iter().all(|scope| is_read_scope(scope)) && confirmed == self.install_defaults()
    }

    /// Grants and sandbox after a confirmed install: exactly what the
    /// consent card listed and the person confirmed (`AppsPageConfirmations`
    /// lists `scopes`, and `optionalScopes` too when the install asks for
    /// them). Two kinds stay out because the card does not grant them: an
    /// elevated scope keeps its own confirmation sheet, and a scope the
    /// tier may never hold (restricted for an unverified app) is refused at
    /// any time. The sandbox stays the tier's default (unverified starts
    /// sandboxed) unless the card granted a scope that reaches out (`net:`,
    /// `integration:`): the person allowed that, so the app may use it.
    pub fn confirmed_install(&self, grant_optional: bool) -> (BTreeSet<String>, bool) {
        let optional = self.optional.iter().filter(|_| grant_optional);
        let grants: BTreeSet<String> = self
            .requested
            .iter()
            .chain(optional)
            .filter(|s| self.grants_on_install(s))
            .cloned()
            .collect();
        let reaches_out = grants.iter().any(|s| cmux_app_manifest::scope_reaches_out(s));
        let sandboxed = self.tier == Tier::Unverified && !reaches_out;
        (grants, sandboxed)
    }
}

/// Elevated scopes (scope-classes.json): never granted at install, for any
/// tier; only an explicit user grant (origin user) adds one. A scope the
/// table does not know (or every scope, if the embedded table failed to
/// load) counts as elevated: fail closed.
pub fn is_elevated(scope: &str) -> bool {
    cmux_app_manifest::scope_info(scope).is_none_or(|info| info.class == ScopeClass::Elevated)
}

/// `<family>:read` and `integration:<provider>:read`.
pub fn is_read_scope(scope: &str) -> bool {
    scope.ends_with(":read")
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Mirror {
    pub revision: u64,
    pub apps: BTreeMap<String, Record>,
    /// Apps installed by the person since automatic sidebar placement shipped.
    /// Old mirrors default to empty, so an upgrade never opts existing installs in.
    #[serde(default, skip_serializing_if = "BTreeSet::is_empty")]
    pub sidebar_auto_place: BTreeSet<String>,
    /// (key, fingerprint) of the latest applied ops, oldest first.
    #[serde(default)]
    pub applied: VecDeque<(String, String)>,
    /// Mirror fields this build does not know (a newer build's, read after a
    /// rollback): written back unchanged.
    #[serde(flatten)]
    pub newer_fields: serde_json::Map<String, serde_json::Value>,
    /// Records as stored, for [`Mirror::to_stored`].
    #[serde(skip)]
    pub stored: StoredRecords,
}

/// Records as `apps.json` held them, so a save writes back what this build
/// did not change. A newer build may add a record field or a source kind; an
/// older build that the person rolls back to must keep such records, never
/// set the file aside or drop the grants in it.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct StoredRecords {
    /// Records this build cannot read (a source kind it does not know, a
    /// field it needs that is missing). The app counts as not installed here,
    /// so it holds no grant; the record is written back while this build
    /// makes no record of its own for the app.
    unreadable: BTreeMap<String, serde_json::Value>,
    /// Records this build reads whose stored form holds more (fields it does
    /// not know): the record as read and its stored form, written back while
    /// the record is unchanged.
    read: BTreeMap<String, (Record, serde_json::Value)>,
}

impl StoredRecords {
    /// Whether `app` has a stored record this build cannot read.
    pub fn unreadable(&self, app: &str) -> bool {
        self.unreadable.contains_key(app)
    }
}

impl Mirror {
    /// The mirror `apps.json` stores as `value`. `None` only when the
    /// mirror's own fields do not parse; a record this build cannot read is
    /// kept aside ([`StoredRecords`]), never a reason to refuse the file.
    pub fn from_stored(mut value: serde_json::Value) -> Option<Self> {
        let object = value.as_object_mut()?;
        let serde_json::Value::Object(apps) = object.remove("apps")? else { return None };
        object.insert("apps".into(), serde_json::Value::Object(serde_json::Map::new()));
        let mut mirror: Mirror = serde_json::from_value(value).ok()?;
        for (app, stored) in apps {
            match serde_json::from_value::<Record>(stored.clone()) {
                Ok(record) => {
                    if serde_json::to_value(&record).ok().as_ref() != Some(&stored) {
                        mirror.stored.read.insert(app.clone(), (record.clone(), stored));
                    }
                    mirror.apps.insert(app, record);
                }
                Err(_) => {
                    mirror.stored.unreadable.insert(app, stored);
                }
            }
        }
        Some(mirror)
    }

    /// The `mirror` member of `apps.json`: this build's records, a record it
    /// did not change as it was stored, and records it cannot read.
    pub fn to_stored(&self) -> serde_json::Result<serde_json::Value> {
        let mut value = serde_json::to_value(self)?;
        if let Some(serde_json::Value::Object(apps)) = value.get_mut("apps") {
            for (app, (read, stored)) in &self.stored.read {
                if self.apps.get(app) == Some(read) {
                    apps.insert(app.clone(), stored.clone());
                }
            }
            for (app, stored) in &self.stored.unreadable {
                if !self.apps.contains_key(app) {
                    apps.insert(app.clone(), stored.clone());
                }
            }
        }
        Ok(value)
    }
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct SetOp {
    pub key: String,
    pub app: String,
    #[serde(default)]
    pub origin: Origin,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub installed: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub enabled: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub hidden: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub hidden_access: Option<HiddenAccess>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sandboxed: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub grant: Option<(String, bool)>,
    /// Extension settings to merge into the record: a value sets the key, `null` resets it to
    /// the manifest default. The supervisor validates them against the manifest first; any
    /// origin may change them (as `cmux settings set` may).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub settings: Option<BTreeMap<String, serde_json::Value>>,
    /// With `installed: true`: the consent card also listed the manifest's
    /// `optionalScopes`, so the install grants them too.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub grant_optional: bool,
    /// With `installed: true`: the [`Facts::scopes_digest`] of the consent card the person
    /// confirmed. A different one refuses the install; a local app installed without one gets
    /// the tier defaults (no card is behind the call).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub scopes_digest: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Op {
    /// A deployment-list app seen for the first time: installed for
    /// everyone with its required scopes, no consent, and `hidden` when the
    /// deployment ships it hidden. Never changes an app that has a record.
    Seed {
        app: String,
        hidden: bool,
    },
    /// Load-time migration: a first-party app removed before the hide-only
    /// rule (its record says installed false) is installed again, hidden
    /// and disabled, with its required scopes. Other apps are not touched.
    Restore {
        app: String,
    },
    Set(SetOp),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Effect {
    /// Delete the app's local storage (uninstall).
    ClearStorage(String),
    /// Stop the app's host (uninstall or disable).
    StopHost(String),
    /// The app's own settings changed: a running host gets the new values live.
    SettingsChanged(String),
    /// Grants or sandbox changed: a running host restarts with the new grant.
    GrantsChanged(String),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Outcome {
    pub mirror: Mirror,
    pub effects: Vec<Effect>,
    /// The key was applied before; nothing changed.
    pub replayed: bool,
    pub changed: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Reject {
    UnknownApp,
    /// The change needs origin `user` (field name).
    Origin(&'static str),
    /// The scope is not in the manifest's scopes or optionalScopes.
    ScopeNotRequested(String),
    /// The app's tier may not hold the scope (restricted or server-only for
    /// an unverified app).
    ScopeRestricted(String),
    /// An elevated scope is granted only with origin user.
    ScopeElevated(String),
    /// A first-party app is hidden, never removed.
    FirstPartyHideOnly,
    /// The change needs an installed app.
    NotInstalled,
    /// The same key was used for a different op.
    KeyConflict,
    /// The app's scopes changed after the consent card the install came from.
    ScopesChanged,
    BadRequest(&'static str),
}

impl Reject {
    pub fn code(&self) -> &'static str {
        match self {
            Self::UnknownApp => "apps.unknown",
            Self::Origin(_) => "apps.origin",
            Self::ScopeNotRequested(_) => "apps.scope",
            Self::ScopeRestricted(_) => "apps.scope_restricted",
            Self::ScopeElevated(_) => "apps.scope_elevated",
            Self::FirstPartyHideOnly => "apps.first_party_hide_only",
            Self::NotInstalled => "apps.notInstalled",
            Self::KeyConflict => "idempotency.conflict",
            Self::ScopesChanged => "apps.scopes_changed",
            Self::BadRequest(_) => "bad-request",
        }
    }

    pub fn message(&self) -> String {
        match self {
            Self::UnknownApp => "no such app".into(),
            Self::Origin(field) => format!("changing {field} needs a user action"),
            Self::ScopeNotRequested(scope) => format!("the app does not request {scope}"),
            Self::ScopeRestricted(scope) => {
                format!("{scope} is restricted: an unverified app cannot hold it")
            }
            Self::ScopeElevated(scope) => {
                format!("{scope} is elevated: only you can grant it, in the confirmation sheet")
            }
            Self::FirstPartyHideOnly => {
                "a first-party app cannot be removed; hide it instead".into()
            }
            Self::NotInstalled => "the app is not installed".into(),
            Self::KeyConflict => "this idempotency key was used for a different change".into(),
            Self::ScopesChanged => {
                "the app's permissions changed since its card was shown: open it again".into()
            }
            Self::BadRequest(message) => (*message).into(),
        }
    }
}

fn fresh(facts: &Facts, source: Source) -> Record {
    let (grants, sandboxed) = facts.install_defaults();
    // An app from a git repository keeps that source on its record.
    let source = if facts.source == Source::Git { Source::Git } else { source };
    Record {
        installed: true,
        source,
        enabled: true,
        hidden: false,
        hidden_access: HiddenAccess::default(),
        settings: BTreeMap::new(),
        sandboxed,
        grants,
    }
}

/// The record an app has before anything was recorded for it.
pub fn absent(source: Source, facts: Option<&Facts>) -> Record {
    Record {
        installed: false,
        source,
        enabled: false,
        hidden: false,
        hidden_access: HiddenAccess::default(),
        settings: BTreeMap::new(),
        sandboxed: facts.is_some_and(|f| f.tier == Tier::Unverified),
        grants: BTreeSet::new(),
    }
}

/// Validates `op` against `mirror` and returns the next mirror and effects.
pub fn reduce(mirror: &Mirror, op: &Op, facts: Option<&Facts>) -> Result<Outcome, Reject> {
    match op {
        Op::Seed { app, hidden } => {
            let facts = facts.ok_or(Reject::UnknownApp)?;
            // A record this build cannot read is the person's (a newer build's): never seeded over.
            if mirror.apps.contains_key(app) || mirror.stored.unreadable(app) {
                return Ok(unchanged(mirror, false));
            }
            let mut next = mirror.clone();
            let mut record = seeded(facts, Source::Default);
            record.hidden = *hidden;
            next.apps.insert(app.clone(), record);
            next.revision += 1;
            Ok(Outcome { mirror: next, effects: vec![], replayed: false, changed: true })
        }
        Op::Restore { app } => {
            let facts = facts.ok_or(Reject::UnknownApp)?;
            let Some(current) = mirror.apps.get(app) else { return Ok(unchanged(mirror, false)) };
            if facts.tier != Tier::FirstParty || current.installed {
                return Ok(unchanged(mirror, false));
            }
            let mut next = mirror.clone();
            // The user turned it off before: it comes back hidden and
            // disabled, so nothing starts that the user stopped.
            let mut record = seeded(facts, current.source);
            record.hidden = true;
            record.enabled = false;
            next.apps.insert(app.clone(), record);
            next.revision += 1;
            Ok(Outcome { mirror: next, effects: vec![], replayed: false, changed: true })
        }
        Op::Set(set) => reduce_set(mirror, set, facts),
    }
}

/// A default app's record: installed with its required scopes without
/// consent, whatever the tier; never an elevated one (that needs a user
/// grant).
fn seeded(facts: &Facts, source: Source) -> Record {
    let mut record = fresh(facts, source);
    record.grants = facts.requested.iter().filter(|s| !is_elevated(s)).cloned().collect();
    record.sandboxed = false;
    record
}

fn unchanged(mirror: &Mirror, replayed: bool) -> Outcome {
    Outcome { mirror: mirror.clone(), effects: vec![], replayed, changed: false }
}

fn fingerprint(set: &SetOp) -> String {
    serde_json::to_string(set).unwrap_or_default()
}

fn reduce_set(mirror: &Mirror, set: &SetOp, facts: Option<&Facts>) -> Result<Outcome, Reject> {
    if set.key.is_empty() || set.key.len() > 256 {
        return Err(Reject::BadRequest("idempotency_key must be 1 to 256 bytes"));
    }
    let print = fingerprint(set);
    if let Some((_, previous)) = mirror.applied.iter().find(|(key, _)| *key == set.key) {
        return if *previous == print {
            Ok(unchanged(mirror, true))
        } else {
            Err(Reject::KeyConflict)
        };
    }
    let current = mirror.apps.get(&set.app);
    let Some(facts) = facts else {
        // An app the catalog no longer has can only be uninstalled.
        let only_uninstall = set.installed == Some(false)
            && set.enabled.is_none()
            && set.hidden.is_none()
            && set.hidden_access.is_none()
            && set.sandboxed.is_none()
            && set.grant.is_none()
            && set.settings.is_none();
        let Some(current) = current.filter(|_| only_uninstall) else {
            return Err(Reject::UnknownApp);
        };
        if set.origin != Origin::User {
            return Err(Reject::Origin("installed"));
        }
        return Ok(commit(
            mirror,
            set,
            &print,
            current,
            absent(current.source, None),
            vec![Effect::StopHost(set.app.clone()), Effect::ClearStorage(set.app.clone())],
        ));
    };
    let before = current.cloned().unwrap_or_else(|| absent(facts.source, Some(facts)));
    // First-party apps ship with cmux: hide them, never remove them.
    if set.installed == Some(false) && facts.tier == Tier::FirstParty {
        return Err(Reject::FirstPartyHideOnly);
    }
    let user = set.origin == Origin::User;
    if set.installed.is_some_and(|i| i != before.installed) && !user {
        return Err(Reject::Origin("installed"));
    }
    if let Some((scope, true)) = &set.grant
        && !user
        && is_elevated(scope)
    {
        return Err(Reject::ScopeElevated(scope.clone()));
    }
    if set.grant.is_some() && !user {
        return Err(Reject::Origin("grants"));
    }
    // Enabling, disabling and the sandbox change what an app may do or
    // break a user's tool: the user decides, in both directions
    // (APPS-ENABLE-ORIGIN).
    if set.enabled.is_some_and(|e| e != before.enabled) && before.installed && !user {
        return Err(Reject::Origin("enabled"));
    }
    if set.sandboxed.is_some_and(|s| s != before.sandboxed) && !user {
        return Err(Reject::Origin("sandboxed"));
    }
    // Agents must not change what the user sees: hiding, showing and the
    // hidden access are the user's too (D55 as amended, request-origin.md).
    if set.hidden.is_some_and(|h| h != before.hidden) && !user {
        return Err(Reject::Origin("hidden"));
    }
    if set.hidden_access.is_some_and(|a| a != before.hidden_access) && !user {
        return Err(Reject::Origin("hidden_access"));
    }
    let installing = set.installed == Some(true) && !before.installed;
    let uninstalling = set.installed == Some(false) && before.installed;
    let mut effects = Vec::new();
    let mut record = if installing {
        // Installing needs origin user: the person confirmed the consent
        // card (a local app's too: `cmux ext dev` and `ext add` ask with it),
        // so the app gets what the card listed, and only while the app still
        // asks for what the card showed (`scopes_digest`). Every card sends
        // its digest (the detail card, the App Store list card, the native
        // sheet; a git install its pinned commit's). An install with no card
        // digest (an older client, a script, `cmux apps set`;
        // `local_reload::seed_customize` installs with no card too) keeps the
        // tier defaults: no card showed the person its scopes.
        if set.scopes_digest.as_ref().is_some_and(|shown| *shown != facts.scopes_digest()) {
            return Err(Reject::ScopesChanged);
        }
        let local = facts.source == Source::Local;
        let (grants, sandboxed) = if set.scopes_digest.is_none() {
            facts.install_defaults()
        } else {
            facts.confirmed_install(set.grant_optional)
        };
        let source = if local { Source::Local } else { Source::User };
        Record { grants, sandboxed, ..fresh(facts, source) }
    } else if uninstalling {
        effects.push(Effect::StopHost(set.app.clone()));
        effects.push(Effect::ClearStorage(set.app.clone()));
        absent(before.source, Some(facts))
    } else {
        before.clone()
    };
    let touches_installed_state = set.enabled.is_some()
        || set.hidden.is_some()
        || set.hidden_access.is_some()
        || set.sandboxed.is_some()
        || set.grant.is_some()
        || set.settings.is_some();
    if !record.installed && touches_installed_state {
        return Err(if uninstalling {
            Reject::BadRequest("an uninstall cannot change other fields")
        } else {
            Reject::NotInstalled
        });
    }
    if let Some(enabled) = set.enabled {
        if record.enabled && !enabled {
            effects.push(Effect::StopHost(set.app.clone()));
        }
        record.enabled = enabled;
    }
    if let Some(hidden) = set.hidden {
        record.hidden = hidden;
    }
    if let Some(access) = set.hidden_access {
        record.hidden_access = access;
    }
    if let Some(sandboxed) = set.sandboxed
        && sandboxed != record.sandboxed
    {
        record.sandboxed = sandboxed;
        effects.push(Effect::GrantsChanged(set.app.clone()));
    }
    if let Some((scope, granted)) = &set.grant {
        if !facts.allows(scope) {
            return Err(Reject::ScopeNotRequested(scope.clone()));
        }
        if *granted && !facts.tier_may_hold(scope) {
            return Err(Reject::ScopeRestricted(scope.clone()));
        }
        let changed = if *granted {
            record.grants.insert(scope.clone())
        } else {
            record.grants.remove(scope)
        };
        if changed {
            effects.push(Effect::GrantsChanged(set.app.clone()));
        }
    }
    if let Some(settings) = &set.settings {
        let before_settings = record.settings.clone();
        for (key, value) in settings {
            if value.is_null() {
                record.settings.remove(key);
            } else {
                record.settings.insert(key.clone(), value.clone());
            }
        }
        if record.settings != before_settings {
            effects.push(Effect::SettingsChanged(set.app.clone()));
        }
    }
    Ok(commit(mirror, set, &print, &before, record, effects))
}

fn commit(
    mirror: &Mirror,
    set: &SetOp,
    print: &str,
    before: &Record,
    record: Record,
    effects: Vec<Effect>,
) -> Outcome {
    let mut next = mirror.clone();
    next.applied.push_back((set.key.clone(), print.to_string()));
    while next.applied.len() > APPLIED_KEYS {
        next.applied.pop_front();
    }
    let changed = *before != record || !mirror.apps.contains_key(&set.app) && record.installed;
    if changed {
        if set.origin == Origin::User && !before.installed && record.installed {
            next.sidebar_auto_place.insert(set.app.clone());
        }
        next.apps.insert(set.app.clone(), record);
        next.revision += 1;
    }
    Outcome { mirror: next, effects, replayed: false, changed }
}

#[cfg(test)]
#[path = "mirror_tests.rs"]
mod tests;
