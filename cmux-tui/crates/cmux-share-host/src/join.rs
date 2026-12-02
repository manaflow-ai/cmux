//! This machine's join to the cmux hub: a single-use `cmj_` join token redeemed for this box's
//! own `cmm_` machine credential (`machine-credential.json` in the node home), the record the
//! share host signs in with to serve Share This Mac with the app closed. Moved from acpmux's
//! `cli/cloud_join` (`join_with_token`, `recovery::join`, `status`) when its daemon went: the
//! join never needed the daemon, only the node home.
//!
//! The join is crash-safe as it was: the credential is proposed by this box, written durably to
//! `machine-join.pending.json` before the redeem, and committed as the record only after the hub
//! confirms it (`GET /v1/machines/credentials/self`), so a join cut short is resumed with the same
//! token and never leaves an unused credential live. The token is read from stdin by the caller
//! and is never in argv, the environment, a file or a message. What the acpmux daemon also wrote
//! at a join (its mesh relay in `config.json`, its consent enrollment window) had no reader left,
//! so this writes neither.

use std::io::Write as _;
use std::path::Path;

use anyhow::{Context as _, Result};
use base64::Engine as _;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use zeroize::Zeroizing;

use crate::fsutil::{private_state_dir, private_state_file, private_state_rw};
use crate::host_fingerprint;
use crate::machine_record::{
    CREDENTIAL_FILE, HeldLock, JOINED_BY_SIGN_IN, MachineCredential, authority, copied_here,
    load_at, other_box, recovery::FILE, safe_id,
};

/// The hub a join with no hub named uses: the production platform.
pub const DEFAULT_HUB: &str = cmux_cloud_client::backend::Backend::Production.platform();
const MAX_TOKEN_BYTES: usize = 512;
/// The pending file of a join made on another box, kept beside, unread.
const COPIED: &str = "machine-join.pending.copied.json";
/// The lock every join and record write in a home holds.
const LOCK: &str = "machine-join.lock";
/// The longest one hub request may take.
const HUB_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(10);

/// Why a join stopped: an exit code (2 usage, 3 refused, 4 hub, 5 local store), a stable code and
/// a message that never holds a token or a credential.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct JoinError {
    pub exit: i32,
    pub code: &'static str,
    pub message: String,
}

impl std::fmt::Display for JoinError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.message)
    }
}

impl std::error::Error for JoinError {}

fn incomplete(exit: i32, message: &str) -> JoinError {
    JoinError { exit, code: "join.incomplete", message: message.to_owned() }
}

fn usage(message: &str) -> JoinError {
    JoinError { exit: 2, code: "join.malformed", message: message.to_owned() }
}

fn hub_error() -> JoinError {
    // retry-prompt-ok: join resumes a side-effecting enrollment; the person chooses when.
    incomplete(4, "join incomplete; hub unavailable or returned an invalid response; rerun join")
}

fn refused() -> JoinError {
    incomplete(
        3,
        // retry-prompt-ok: a choice of the person's: the original token or a fresh one.
        "join incomplete; enrollment refused; rerun with the original token or obtain fresh enrollment",
    )
}

fn store_error(cause: impl std::fmt::Display) -> JoinError {
    JoinError {
        exit: 5,
        code: "join.store",
        message: format!("local machine store unavailable: {cause:#}"),
    }
}

/// What began a join made by signing in (`cmux device add --hub` joining this Mac as the person
/// who added a machine): recorded as `joined_by: sign-in` under that account.
#[derive(Debug, Clone)]
pub struct SignIn {
    pub owner: String,
}

/// One join.
#[derive(Default)]
pub struct JoinRequest {
    /// The hub origin; `CMUX_PLATFORM_ORIGIN`, else production, when absent.
    pub hub: Option<String>,
    /// The machine's name; this box's host name when absent.
    pub name: Option<String>,
    /// Swap a credential this box already holds for the new token's.
    pub replace: bool,
    /// The `cmj_` token, from stdin. None resumes a join cut short (which needs it again) or
    /// answers an existing join.
    pub token: Option<Zeroizing<String>>,
    pub sign_in: Option<SignIn>,
}

/// What a join did.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Joined {
    /// False when this box was already joined and nothing was redeemed.
    pub joined: bool,
    pub machine_id: String,
    pub team_id: String,
    pub name: String,
    pub hub_origin: String,
    pub user_id: Option<String>,
}

impl Joined {
    fn of(record: &MachineCredential, joined: bool) -> Self {
        Self {
            joined,
            machine_id: record.machine_id.clone(),
            team_id: record.team_id.clone(),
            name: record.name.clone(),
            hub_origin: record.hub_origin.clone(),
            user_id: record.user_id.clone(),
        }
    }

    /// The `--json` answer (the shape `acpmux host join --json` printed).
    pub fn to_value(&self) -> Value {
        json!({"joined": self.joined, "alreadyJoined": !self.joined, "machineId": self.machine_id,
               "teamId": self.team_id, "name": self.name, "hubOrigin": self.hub_origin})
    }
}

/// The token in `text` (one line from stdin), checked: `cmj_` and a bounded URL-safe body.
pub fn parse_token_text(text: &str) -> Result<String, JoinError> {
    let token = text.trim();
    if token.is_empty() {
        return Err(usage("join token is empty"));
    }
    if !token.starts_with("cmj_")
        || token.len() <= 4
        || token.len() > MAX_TOKEN_BYTES
        || token.bytes().skip(4).any(|b| !(b.is_ascii_alphanumeric() || b == b'_' || b == b'-'))
    {
        return Err(usage("join token is malformed"));
    }
    Ok(token.to_owned())
}

/// `value`, else `CMUX_PLATFORM_ORIGIN`, else production: an https origin (http only to a
/// loopback host) with nothing after the host and port.
pub fn hub_origin(value: Option<String>) -> Result<String> {
    let named = value.or_else(cmux_cloud_client::backend::platform_origin_env);
    let value = named.clone().unwrap_or_else(|| DEFAULT_HUB.to_owned());
    let parsed =
        url::Url::parse(value.trim()).map_err(|_| anyhow::anyhow!("hub origin is malformed"))?;
    let loopback = matches!(parsed.host_str(), Some("localhost" | "127.0.0.1" | "[::1]"));
    anyhow::ensure!(
        parsed.scheme() == "https" || (parsed.scheme() == "http" && loopback),
        "hub origin must use https"
    );
    anyhow::ensure!(
        parsed.path() == "/"
            && parsed.username().is_empty()
            && parsed.password().is_none()
            && parsed.query().is_none()
            && parsed.fragment().is_none(),
        "hub origin must contain only scheme, host and port"
    );
    let origin = parsed.origin().ascii_serialization();
    if named.is_some() {
        // The person named this host; a redirect off it is still checked.
        cmux_egress::allow_named(&origin);
    }
    Ok(origin)
}

/// The hub's client, as `bearer` when given, with the join's 10 s deadline and no redirects.
fn hub_client(hub: &str, bearer: Option<&str>) -> Result<cmux_cloud_client::Client> {
    cmux_cloud_client::client_for(
        hub,
        bearer,
        None,
        concat!("cmux-share-host/", env!("CARGO_PKG_VERSION")),
        HUB_TIMEOUT,
    )
    .context("build hub client")
}

/// This box's host name as a machine name: its first label, lowercased, when it is one.
pub fn host_label() -> String {
    let mut buffer = [0u8; 256];
    // SAFETY: the buffer is valid for its length; gethostname writes at most that many bytes and
    // the result is read only up to the first NUL.
    let named = unsafe { libc::gethostname(buffer.as_mut_ptr().cast(), buffer.len()) } == 0;
    let end = buffer.iter().position(|byte| *byte == 0).unwrap_or(buffer.len());
    let host = if named {
        String::from_utf8_lossy(buffer.get(..end).unwrap_or_default()).into_owned()
    } else {
        String::new()
    };
    let first = host.split('.').next().unwrap_or_default().to_ascii_lowercase();
    let ok = !first.is_empty()
        && first.len() <= 63
        && first.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_');
    if ok { first } else { "host".into() }
}

fn valid_name(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 63
        && !name.chars().any(char::is_control)
        && !name.contains("cmj_")
        && !name.contains("cmm_")
}

/// The `platform` a join proposes.
fn this_platform() -> &'static str {
    if cfg!(target_os = "macos") { "macos" } else { "linux" }
}

/// The proposed credential, durable before the redeem. Never holds a join token.
#[derive(Serialize, Deserialize)]
struct Pending {
    version: u8,
    credential: String,
    hub: String,
    name: String,
    hostname: String,
    platform: String,
    wg_public_key: String,
    prior: Option<MachineCredential>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    host_fingerprint: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    joined_by: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    capabilities: Option<Vec<String>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    owner: Option<String>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    named: bool,
}

impl Pending {
    fn by_sign_in(&self) -> bool {
        self.joined_by.as_deref() == Some(JOINED_BY_SIGN_IN)
    }
}

/// The join lock of `home` (made private first); a second join exits instead of waiting.
fn lock(home: &Path) -> Result<HeldLock, JoinError> {
    private_state_dir(home).map_err(store_error)?;
    let file = private_state_rw(&home.join(LOCK)).map_err(store_error)?;
    HeldLock::take(file, "another machine join is in progress; retry when it finishes")
        .map_err(store_error)
}

fn read_pending(home: &Path) -> Result<Option<Pending>, JoinError> {
    let path = home.join(FILE);
    match std::fs::symlink_metadata(&path) {
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(store_error(e)),
        Ok(_) => {}
    }
    let p: Pending = private_state_file(&path)
        .and_then(|f| Ok(serde_json::from_reader(std::io::BufReader::new(f))?))
        .map_err(store_error)?;
    let decoded = base64::engine::general_purpose::URL_SAFE_NO_PAD
        .decode(p.credential.strip_prefix("cmm_").unwrap_or_default());
    let valid = decoded.is_ok_and(|bytes| {
        bytes.len() == 32
            && format!("cmm_{}", base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(bytes))
                == p.credential
    });
    if p.version != 1
        || !valid
        || hub_origin(Some(p.hub.clone())).ok().as_deref() != Some(&p.hub)
        || !valid_name(&p.name)
        || !matches!(p.platform.as_str(), "macos" | "linux" | "windows")
    {
        return Err(store_error("the pending join is damaged"));
    }
    Ok(Some(p))
}

/// Sets aside a pending join proposed on another box before anything could send its credential;
/// the node key beside it is that box's too, so it is recorded as copied. The caller holds the
/// lock.
fn set_aside_copied_pending(home: &Path, current: Option<&str>) -> Result<bool, JoinError> {
    let Some(p) = read_pending(home)? else { return Ok(false) };
    let copied = other_box(home, p.host_fingerprint.as_deref(), current);
    if copied {
        cmux_node_key::record_copied_key(home).map_err(store_error)?;
        std::fs::rename(home.join(FILE), home.join(COPIED)).map_err(store_error)?;
        sync_ancestors(home).map_err(store_error)?;
    }
    Ok(copied)
}

/// `bytes` at `path`, owner-only, through an exclusive temporary file that is synced, then renamed
/// over `path` (`replace`) or hard-linked to it (a file already there fails). Never follows a
/// symlink. The caller holds the lock.
fn write_durable(path: &Path, bytes: &[u8], replace: bool) -> Result<()> {
    use std::os::unix::fs::OpenOptionsExt as _;
    let parent = path.parent().context("no parent folder")?;
    private_state_dir(parent)?;
    let check = || -> Result<()> {
        match std::fs::symlink_metadata(path) {
            Ok(_) => {
                anyhow::ensure!(replace, "{} already exists", path.display());
                private_state_file(path)?;
            }
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
            Err(e) => return Err(e.into()),
        }
        Ok(())
    };
    check()?;
    let mut nonce = [0u8; 16];
    getrandom::fill(&mut nonce).map_err(|e| anyhow::anyhow!("random: {e}"))?;
    let nonce: String = nonce.iter().map(|b| format!("{b:02x}")).collect();
    let temp = parent.join(format!(".machine-join-{nonce}.tmp"));
    let mut file = std::fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW | libc::O_CLOEXEC)
        .open(&temp)?;
    let result = (|| {
        file.write_all(bytes)?;
        file.sync_all()?;
        // Every writer holds the lock; the destination is checked again, never followed.
        check()?;
        if replace {
            std::fs::rename(&temp, path)?;
        } else {
            std::fs::hard_link(&temp, path)?;
        }
        sync_ancestors(parent)
    })();
    let _ = std::fs::remove_file(&temp); // only the file this call created
    result
}

/// Syncs every ancestor of `dir`: a leaf fsync alone does not make its own name durable.
fn sync_ancestors(dir: &Path) -> Result<()> {
    for ancestor in std::fs::canonicalize(dir)?.ancestors() {
        std::fs::File::open(ancestor)?.sync_all()?;
    }
    Ok(())
}

enum Probe {
    Live(Box<MachineCredential>),
    Unknown,
    Revoked,
}

/// The hub's answer for the proposed credential: live (and the record it makes), unknown (the
/// redeem did not land) or revoked.
async fn probe(p: &Pending) -> Result<Probe, JoinError> {
    let answer = hub_client(&p.hub, Some(&p.credential))
        .map_err(|_| hub_error())?
        .machine_redeem_self()
        .await;
    let body = match answer {
        Ok(body) => body.into_inner(),
        Err(error) => {
            let error = cmux_cloud_client::ApiError::from_api(error).await;
            return match (error.status, error.code.as_deref()) {
                (Some(401), Some("machine.unknown")) => Ok(Probe::Unknown),
                (Some(401), Some("machine.revoked")) => Ok(Probe::Revoked),
                _ => Err(hub_error()),
            };
        }
    };
    let id = |value: &str| safe_id(value).ok_or_else(hub_error);
    let machine_id = id(&body.machine_id)?;
    let team_id = id(&body.team_id)?;
    let name = id(&body.name)?;
    let generation =
        u64::try_from(body.credential_generation).ok().filter(|n| *n > 0).ok_or_else(hub_error)?;
    if body.wg_public_key != p.wg_public_key
        || body.platform != p.platform
        || body.hostname != p.hostname
        || name != p.name
        || body.join_token_id.is_empty()
        || body.expires_at.is_empty()
    {
        return Err(hub_error());
    }
    if let Some(old) = &p.prior
        && (old.machine_id != machine_id
            || old.team_id != team_id
            || generation <= old.credential_generation)
    {
        return Err(hub_error());
    }
    Ok(Probe::Live(Box::new(MachineCredential {
        credential: p.credential.clone(),
        machine_id,
        team_id,
        name,
        hub_origin: p.hub.clone(),
        last_heartbeat: None,
        revoked: false,
        wg_public_key: p.wg_public_key.clone(),
        credential_generation: generation,
        user_id: body.user_id.as_ref().and_then(|user| safe_id(&user.to_string())),
        host_fingerprint: host_fingerprint::current(),
        cloned: false,
        joined_by: None,
        capabilities: None,
        cloned_on: None,
        named: p.named,
    })))
}

/// The record a probed join stores: what began it, whose it is and what it said it can do come
/// from the proposal. A sign-in's join is recorded under the account that began it; the hub's
/// `userId`, when it names one, has to agree.
fn completed_record(
    p: &Pending,
    probed: &MachineCredential,
) -> Result<MachineCredential, JoinError> {
    let user_id = if p.by_sign_in() {
        if let (Some(owner), Some(redeemed)) = (p.owner.as_deref(), probed.user_id.as_deref())
            && owner != redeemed
        {
            return Err(incomplete(3, "the hub joined this machine for another account"));
        }
        p.owner.clone()
    } else {
        probed.user_id.clone()
    };
    Ok(MachineCredential {
        joined_by: p.joined_by.clone(),
        capabilities: p.capabilities.clone(),
        user_id,
        ..probed.clone()
    })
}

/// Commits a confirmed join: the consent requirement, then the record, then the pending proof
/// removed. The caller holds the lock.
fn complete(home: &Path, p: &Pending, probed: &MachineCredential) -> Result<Joined, JoinError> {
    let record = completed_record(p, probed)?;
    // The record replaced here may be the only evidence this home is a copy: recorded first.
    if let Some(old) = load_at(home).map_err(store_error)? {
        let _ = copied_here(home, &old, host_fingerprint::current().as_deref());
    }
    authority().and_then(|a| a.enroll_as(p.by_sign_in())).map_err(store_error)?;
    let bytes = Zeroizing::new(serde_json::to_vec(&record).map_err(store_error)?);
    write_durable(&home.join(CREDENTIAL_FILE), &bytes, true).map_err(store_error)?;
    private_state_file(&home.join(FILE)).map_err(store_error)?;
    std::fs::remove_file(home.join(FILE)).map_err(store_error)?;
    sync_ancestors(home).map_err(store_error)?;
    Ok(Joined::of(&record, true))
}

/// A record that may prove a replacement: the hub still knows it as this machine. None when the
/// hub revoked or forgot it.
async fn replacement_proof(
    mut old: MachineCredential,
) -> Result<Option<MachineCredential>, JoinError> {
    let hub = hub_origin(Some(old.hub_origin.clone())).map_err(store_error)?;
    let answer = hub_client(&hub, Some(&old.credential))
        .map_err(|_| hub_error())?
        .machine_redeem_self()
        .await;
    let body = match answer {
        Ok(body) => body.into_inner(),
        Err(error) => {
            let error = cmux_cloud_client::ApiError::from_api(error).await;
            if error.status == Some(401)
                && matches!(error.code.as_deref(), Some("machine.revoked" | "machine.unknown"))
            {
                return Ok(None);
            }
            return Err(hub_error());
        }
    };
    if *body.machine_id != old.machine_id
        || *body.team_id != old.team_id
        || body.wg_public_key != old.wg_public_key
    {
        return Err(hub_error());
    }
    old.credential_generation = u64::try_from(body.credential_generation)
        .ok()
        .filter(|n| *n > 0 && *n >= old.credential_generation)
        .ok_or_else(hub_error)?;
    Ok(Some(old))
}

/// A new proposal, durable before anything is sent. The caller holds the lock.
#[allow(clippy::too_many_arguments, reason = "the proposal's facts, from its two callers")]
fn new_pending(
    home: &Path,
    hub: String,
    name: String,
    named: bool,
    prior: Option<MachineCredential>,
    overwrite: bool,
    joined_by: Option<String>,
    owner: Option<String>,
) -> Result<Pending, JoinError> {
    let mut random = Zeroizing::new([0u8; 32]);
    getrandom::fill(&mut *random).map_err(store_error)?;
    // A node key recorded as copied from another machine is never proposed: replaced first.
    cmux_node_key::replace_copied_at(home).map_err(store_error)?;
    let p = Pending {
        version: 1,
        credential: format!(
            "cmm_{}",
            base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(*random)
        ),
        hub,
        name,
        hostname: host_label(),
        platform: this_platform().to_owned(),
        wg_public_key: cmux_node_key::load_or_create_at(home)
            .map_err(store_error)?
            .public_key_b64(),
        prior,
        host_fingerprint: host_fingerprint::current(),
        joined_by,
        // This host runs no vault egress proxy: an empty list (a missing one reads as a machine
        // joined before the hub took the list).
        capabilities: Some(Vec::new()),
        owner,
        named,
    };
    let bytes = Zeroizing::new(serde_json::to_vec(&p).map_err(store_error)?);
    write_durable(&home.join(FILE), &bytes, overwrite).map_err(store_error)?;
    Ok(p)
}

/// The live join in `home` this box may answer with, unless `replace` asks for a new one: not a
/// copy of another box's record. The caller holds the lock.
fn existing_join(home: &Path, replace: bool) -> Result<Option<Joined>, JoinError> {
    let Some(record) = load_at(home).map_err(store_error)? else { return Ok(None) };
    if replace
        || read_pending(home)?.is_some()
        || copied_here(home, &record, host_fingerprint::current().as_deref())
    {
        return Ok(None);
    }
    let sign_in = record.joined_by.as_deref() == Some(JOINED_BY_SIGN_IN);
    authority().and_then(|authority| authority.enroll_as(sign_in)).map_err(store_error)?;
    Ok(Some(Joined::of(&record, false)))
}

/// Joins this box (node home `home`) to the hub with `request`'s token: the record the share host
/// serves with. An existing live join answers as it is (`joined: false`) unless `replace`; a join
/// cut short is resumed and needs its original token.
pub async fn join(home: &Path, request: JoinRequest) -> Result<Joined, JoinError> {
    crate::home::enter(home);
    if std::fs::symlink_metadata(home).is_ok_and(|m| m.file_type().is_symlink()) {
        return Err(store_error(format!("{} is a symlink; join a real folder", home.display())));
    }
    let _lock = lock(home)?;
    let JoinRequest { hub, name, replace, token, sign_in } = request;
    let current = host_fingerprint::current();
    set_aside_copied_pending(home, current.as_deref())?;
    let mut pending = if let Some(p) = read_pending(home)? {
        if hub.as_ref().is_some_and(|h| hub_origin(Some(h.clone())).ok().as_deref() != Some(&p.hub))
            || name.as_ref().is_some_and(|n| n != &p.name)
        {
            return Err(incomplete(2, "join incomplete; retry with the original hub and name"));
        }
        match probe(&p).await? {
            Probe::Live(record) => return complete(home, &p, &record),
            Probe::Revoked if replace && token.is_some() => {
                new_pending(home, p.hub, p.name, p.named, None, true, p.joined_by, p.owner)?
            }
            Probe::Revoked => return Err(incomplete(3, "revoked: run machine add again")),
            Probe::Unknown => p,
        }
    } else {
        if let Some(joined) = existing_join(home, replace)? {
            return Ok(joined);
        }
        if token.is_none() {
            return Err(incomplete(2, "join token must be provided on stdin"));
        }
        let hub = hub_origin(hub).map_err(|_| usage("hub origin is malformed"))?;
        let named = name.is_some() && sign_in.is_none();
        let name = name.unwrap_or_else(host_label);
        if !valid_name(&name) {
            return Err(usage("machine name is malformed"));
        }
        let prior = if replace {
            match load_at(home).map_err(store_error)? {
                // A copy never proves a replacement with the original box's credential.
                Some(old) if !copied_here(home, &old, current.as_deref()) => {
                    replacement_proof(old).await?
                }
                _ => None,
            }
        } else {
            None
        };
        if prior.as_ref().is_some_and(|old| old.hub_origin != hub) {
            return Err(incomplete(3, "existing enrollment cannot authorize replacement"));
        }
        let (joined_by, owner) = match sign_in {
            Some(SignIn { owner }) => (Some(JOINED_BY_SIGN_IN.to_owned()), Some(owner)),
            None => (None, None),
        };
        new_pending(home, hub, name, named, prior, false, joined_by, owner)?
    };
    pending.capabilities.get_or_insert_with(Vec::new);
    let token = token
        .ok_or_else(|| incomplete(2, "join incomplete; original join token required on stdin"))?;
    authority().and_then(|a| a.enroll_as(pending.by_sign_in())).map_err(store_error)?;
    let mut body = json!({"token": token.as_str(), "proposedCredential": pending.credential,
        "name": pending.name, "hostname": pending.hostname, "platform": pending.platform,
        "wgPublicKey": pending.wg_public_key, "capabilities": pending.capabilities});
    if let Some(old) = &pending.prior
        && let Some(fields) = body.as_object_mut()
    {
        fields.insert("replaceCredential".into(), json!(old.credential));
    }
    // The spec's own limits are checked as the hub would: a body it would refuse is never sent.
    let body: cmux_cloud_client::types::JoinRedeem =
        serde_json::from_value(body).map_err(|_| refused())?;
    let answer =
        hub_client(&pending.hub, None).map_err(|_| hub_error())?.machine_redeem_redeem(&body).await;
    drop(body);
    if let Err(e) = answer {
        let e = cmux_cloud_client::ApiError::from_api(e).await;
        return Err(match e.status {
            Some(400 | 401 | 404 | 409 | 410) => refused(),
            _ => incomplete(4, &refused().message),
        });
    }
    match probe(&pending).await? {
        Probe::Live(record) => complete(home, &pending, &record),
        Probe::Revoked => Err(incomplete(3, "revoked: run machine add again")),
        Probe::Unknown => Err(hub_error()),
    }
}

/// This box's live join in `home`, read only: not revoked and not a copy of another box's.
pub fn joined_here(home: &Path) -> Option<Joined> {
    crate::home::enter(home);
    let record = load_at(home).ok().flatten()?;
    if record.revoked || copied_here(home, &record, host_fingerprint::current().as_deref()) {
        return None;
    }
    Some(Joined::of(&record, false))
}

/// `cmux host join --status`: this box's join as `acpmux host join --status --json` answered it
/// (`credentialPresent`, `machineId`, `revoked`, `joinIncomplete`, `cloned`, and `daemonRunning`,
/// now whether `cmux share-host serve` answers), asking the hub whether the credential is live.
pub async fn status(home: &Path, hub: Option<String>) -> Result<Value> {
    crate::home::enter(home);
    let pending = read_pending(home).ok().flatten().map(|p| p.hub);
    let fallback = match &pending {
        Some(hub) => hub.clone(),
        None => hub_origin(hub)?,
    };
    let record = load_at(home)?.unwrap_or(MachineCredential {
        name: host_label(),
        hub_origin: fallback,
        ..Default::default()
    });
    let cloned = copied_here(home, &record, host_fingerprint::current().as_deref());
    let running = tokio::task::spawn_blocking(crate::cli::status_blocking)
        .await
        .ok()
        .is_some_and(|status| status.get("running").and_then(Value::as_bool) == Some(true));
    let present = !record.credential.is_empty() && !cloned;
    let mut out = json!({"credentialPresent": present, "machineId": record.machine_id,
        "teamId": record.team_id, "hubOrigin": record.hub_origin, "hubReachable": false,
        "lastHeartbeat": record.last_heartbeat, "revoked": record.revoked,
        "wgPublicKey": (!cloned).then_some(record.wg_public_key.clone()),
        "credentialStore": "file", "credentialPath": home.join(CREDENTIAL_FILE),
        "daemonRunning": running, "userId": record.user_id,
        "joinIncomplete": pending.is_some(), "cloned": cloned});
    if present {
        let hub = hub_origin(Some(record.hub_origin.clone()))?;
        let answer = hub_client(&hub, Some(&record.credential))?.machine_redeem_self().await;
        let status = match answer {
            Ok(_) => Some(200),
            Err(error) => cmux_cloud_client::ApiError::from_api(error).await.status,
        };
        if let Some(status) = status {
            out["hubReachable"] = json!(true);
            if status == 401 {
                out["revoked"] = json!(true);
            }
        }
    }
    Ok(out)
}
