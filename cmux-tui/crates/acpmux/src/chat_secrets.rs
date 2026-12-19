//! Secrets scoped to one chat (hq RFD "Sandboxing and lockdown for Cloud, AutoCloud and the app",
//! first slice: per-chat secret scoping).
//!
//! Leo, 2026-11-25: "security/sandboxing... how will that work? what about if someone wants to
//! lock down a vm? lock down their app?"
//!
//! A machine-wide secret (`~/.config/cmux/machine-secrets.env`, `login_env.rs`) reaches every
//! agent on the machine, so a prompt injection in one chat can read the token another chat was
//! given and send it out. A chat secret reaches one chat only:
//!
//! - The person sets it with `_acpmux/chat_secrets_set {sessionId, secrets: {NAME: value},
//!   ttlSeconds?}` from their own connection (`hub/person.rs`); an agent on the unix socket is
//!   refused, so one chat cannot plant a value in another. `_acpmux/chat_secrets_clear
//!   {sessionId}` drops them; `_acpmux/chat_secrets_list {sessionId}` answers names and
//!   seconds left, never a value.
//! - The value lives in this daemon's memory only, zeroed when dropped: never in a record, the
//!   store, a log, a reply or a file. It is given to the chat's agent in its environment when
//!   that agent starts ([`apply`], from `agent/command.rs`), and to no other session's.
//! - It expires: [`DEFAULT_TTL`] unless the person asks for less or more, at most [`MAX_TTL`].
//!   An expired value is dropped and is not given to the next start; a running agent keeps the
//!   environment it started with until it restarts. Purging the chat drops its values.
//! - Names are those a machine declaration may carry (`login_env::machine_env_name_allowed`):
//!   never a loader, PATH, HOME or a `CMUX_`/`ACPMUX_` name. A chat value wins over a
//!   machine-wide value of the same name for that chat.

use std::collections::{BTreeMap, HashMap};
use std::sync::{LazyLock, Mutex};
use std::time::{Duration, Instant};
use zeroize::Zeroizing;

/// How long a chat secret lives when the person names no TTL.
pub const DEFAULT_TTL: Duration = Duration::from_secs(60 * 60);
/// The longest a chat secret may live.
pub const MAX_TTL: Duration = Duration::from_secs(24 * 60 * 60);
/// Names one chat may hold.
pub const MAX_NAMES: usize = 32;
/// The largest value: 64 KiB.
pub const MAX_VALUE_BYTES: usize = 64 * 1024;
/// Chats holding secrets at once; past it the set is refused (never a silent drop).
pub const MAX_CHATS: usize = 4096;

struct Entry {
    value: Zeroizing<String>,
    until: Instant,
}

static STORE: LazyLock<Mutex<HashMap<String, BTreeMap<String, Entry>>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

fn store() -> std::sync::MutexGuard<'static, HashMap<String, BTreeMap<String, Entry>>> {
    STORE.lock().unwrap_or_else(|e| e.into_inner())
}

/// Drops every expired value (and a chat left with none).
fn sweep(map: &mut HashMap<String, BTreeMap<String, Entry>>, now: Instant) {
    map.retain(|_, names| {
        names.retain(|_, e| e.until > now);
        !names.is_empty()
    });
}

/// Why a set was refused. Names the name, never the value.
#[derive(Debug, PartialEq, Eq)]
pub enum Refused {
    Name(String),
    Value(String),
    TooMany,
    Ttl,
    Full,
}

impl std::fmt::Display for Refused {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Name(n) => write!(
                f,
                "{n} can't be a chat secret: a name is letters, digits and _, never a loader, \
                 PATH, HOME or a CMUX_/ACPMUX_ name"
            ),
            Self::Value(n) => write!(f, "{n}'s value is empty, has a NUL or is over 64 KiB"),
            Self::TooMany => write!(f, "a chat holds at most {MAX_NAMES} secrets"),
            Self::Ttl => write!(f, "ttlSeconds is 1 to {}", MAX_TTL.as_secs()),
            Self::Full => write!(f, "this daemon holds secrets for {MAX_CHATS} chats already"),
        }
    }
}

/// Sets `pairs` for `session` (adding to, or replacing names of, what it holds), each living
/// `ttl` ([`DEFAULT_TTL`] when None). All or nothing. Returns the names the chat now holds.
pub fn set(
    session: &str,
    pairs: Vec<(String, Zeroizing<String>)>,
    ttl: Option<Duration>,
) -> Result<Vec<String>, Refused> {
    let ttl = ttl.unwrap_or(DEFAULT_TTL);
    if ttl.is_zero() || ttl > MAX_TTL {
        return Err(Refused::Ttl);
    }
    for (name, value) in &pairs {
        if !crate::login_env::machine_env_name_allowed(name) {
            return Err(Refused::Name(name.clone()));
        }
        if !value_ok(value) {
            return Err(Refused::Value(name.clone()));
        }
    }
    let now = Instant::now();
    let mut map = store();
    sweep(&mut map, now);
    if !map.contains_key(session) && map.len() >= MAX_CHATS {
        return Err(Refused::Full);
    }
    let held = map.get(session);
    let after = pairs
        .iter()
        .map(|(n, _)| n.as_str())
        .chain(held.into_iter().flat_map(|h| h.keys().map(String::as_str)))
        .collect::<std::collections::BTreeSet<_>>()
        .len();
    if after > MAX_NAMES {
        return Err(Refused::TooMany);
    }
    let names = map.entry(session.to_owned()).or_default();
    for (name, value) in pairs {
        names.insert(name, Entry { value, until: now + ttl });
    }
    Ok(names.keys().cloned().collect())
}

/// Whether `value` may be a chat secret's: not empty, no NUL, at most [`MAX_VALUE_BYTES`].
pub fn value_ok(value: &str) -> bool {
    !value.is_empty() && value.len() <= MAX_VALUE_BYTES && !value.contains('\0')
}

/// The field of a move's finish that carries values its person offered the target (RFD 0181 B7
/// step 9, `cli/run/session_move_secret_offer.rs`): `{NAME: value}`. Taken as the finish's
/// credential is (`server/chats.rs`, `agent_credentials::admit`): from this machine's socket,
/// never an agent's connection.
pub const MOVE_FIELD: &str = "chatSecrets";

/// Whether this daemon takes the values a move offers: with the manifest's switch, as the ask
/// they answer (`hub/transfer_env_ask.rs`); a test build always, so a finish can be driven.
pub fn move_offers_on() -> bool {
    cfg!(test) || crate::session_manifest::on()
}

/// Whether a move may offer `name`: one a chat secret may have, and never a provider login or
/// auth credential (`agent_credentials::NAMES` or `agent_credentials::UNSET`).
pub fn offerable(name: &str) -> bool {
    crate::login_env::machine_env_name_allowed(name)
        && !crate::agent_credentials::NAMES.contains(&name)
        && !crate::agent_credentials::UNSET.contains(&name)
}

/// Values a move offers. Its `Debug` prints names only, so no log or panic shows a value.
#[derive(Clone, Default, PartialEq, Eq)]
pub struct Offered(pub Vec<(String, Zeroizing<String>)>);

impl std::fmt::Debug for Offered {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_list().entries(self.names()).finish()
    }
}

impl Offered {
    pub fn names(&self) -> impl Iterator<Item = &str> {
        self.0.iter().map(|(n, _)| n.as_str())
    }

    /// The finish's [`MOVE_FIELD`]; None when nothing is offered.
    pub fn to_finish(&self) -> Option<serde_json::Value> {
        (!self.0.is_empty()).then(|| {
            let map = self.0.iter().map(|(n, v)| (n.clone(), serde_json::json!(v.as_str())));
            serde_json::Value::Object(map.collect())
        })
    }

    /// What a finish offers, by every rule a set has, before anything is imported; nothing when
    /// absent or `!on` (`ACPMUX_SESSION_MANIFEST`, [`move_offers_on`]). A field present but not
    /// a map of names to strings is refused whole.
    pub fn from_finish(on: bool, params: &serde_json::Value) -> Result<Self, Refused> {
        let Some(field) = params.get(MOVE_FIELD).filter(|v| on && !v.is_null()) else {
            return Ok(Self::default());
        };
        let map = field.as_object().ok_or_else(|| Refused::Name(MOVE_FIELD.to_owned()))?;
        if map.len() > MAX_NAMES {
            return Err(Refused::TooMany);
        }
        let mut pairs = Vec::with_capacity(map.len());
        for (name, value) in map {
            if !offerable(name) {
                return Err(Refused::Name(name.clone()));
            }
            match value.as_str().filter(|v| value_ok(v)) {
                Some(v) => pairs.push((name.clone(), Zeroizing::new(v.to_owned()))),
                None => return Err(Refused::Value(name.clone())),
            }
        }
        Ok(Self(pairs))
    }

    /// Sets the values for the chat `session` arriving here, with the default TTL. They are
    /// dropped again unless [`Planted::keep`] says the chat landed.
    pub fn plant(self, session: &str) -> Result<Planted, Refused> {
        let names: Vec<String> = self.names().map(str::to_owned).collect();
        if !names.is_empty() {
            set(session, self.0, None)?;
        }
        Ok(Planted { session: session.to_owned(), names, keep: false })
    }
}

/// Values a move's finish set before its import; dropped when this is, unless kept.
pub struct Planted {
    session: String,
    names: Vec<String>,
    keep: bool,
}

impl Planted {
    /// The chat landed here: its values stay for its starts, until their TTL.
    pub fn keep(mut self) {
        self.keep = true;
    }
}

impl Drop for Planted {
    fn drop(&mut self) {
        if self.keep || self.names.is_empty() {
            return;
        }
        let mut map = store();
        if let Some(held) = map.get_mut(&self.session) {
            for name in &self.names {
                held.remove(name);
            }
            if held.is_empty() {
                map.remove(&self.session);
            }
        }
    }
}

/// Drops every secret `session` holds; how many there were.
pub fn clear(session: &str) -> usize {
    store().remove(session).map_or(0, |names| names.len())
}

/// The names `session` holds and the whole seconds each has left. Never a value.
pub fn list(session: &str) -> Vec<(String, u64)> {
    let now = Instant::now();
    let mut map = store();
    sweep(&mut map, now);
    map.get(session)
        .map(|names| {
            names.iter().map(|(n, e)| (n.clone(), e.until.saturating_duration_since(now).as_secs()))
        })
        .into_iter()
        .flatten()
        .collect()
}

/// The live values of `session`, for its agent's start only.
fn values(session: &str) -> Vec<(String, Zeroizing<String>)> {
    let now = Instant::now();
    let mut map = store();
    sweep(&mut map, now);
    map.get(session)
        .map(|names| names.iter().map(|(n, e)| (n.clone(), e.value.clone())).collect())
        .unwrap_or_default()
}

/// Resolve and validate one snapshot. A concurrent secret update
/// applies on the next launch, never between checking and applying.
pub(crate) fn apply_checked(
    cmd: &mut tokio::process::Command,
    session: Option<&str>,
    chief: Option<&crate::config::HarnessProfile>,
) -> anyhow::Result<()> {
    let Some(session) = session else { return Ok(()) };
    let secrets = values(session);
    if let Some(profile) = chief
        && profile.env.contains_key(crate::byo_endpoint::CMUX_HELPER_TTL_ENV)
        && profile.env.contains_key(crate::byo_endpoint::OWN_ENDPOINT_KEY)
        && secrets.iter().any(|(k, _)| crate::config::chief_builtins::cloud::reserved_model_key(k))
    {
        anyhow::bail!(
            "Chief cmux models cannot combine app authentication with provider overrides in chat secrets"
        );
    }
    for (name, value) in secrets {
        cmd.env(name, value.as_str());
    }
    Ok(())
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "chat_secrets_tests.rs"]
mod tests;
