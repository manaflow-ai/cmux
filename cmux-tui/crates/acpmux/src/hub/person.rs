//! Only the person-facing app may allow (cx-1l61).
//!
//! Agents run as the user and can reach the CLI or socket, so could allow their own prompts
//! or set approve-all. The app proves the person with a per-launch 32-byte key, in memory
//! only (no env, argv, file, log or child), learned on paths an agent cannot take:
//! - signed daemon (Release): `_acpmux/person_enroll` from the signed app containing this binary
//!   by audit token (`cmux_link::app_caller`, prover A of plans/cmux-next/identity.md).
//! - unsigned (DEV, tests): `--person-key-fd` at spawn only, then closed; a signed daemon ignores
//!   it (a same-uid process could restart it with its own key).
//! - unsigned Cloud (Linux, not root): the root provisioning exec enrolls the running daemon
//!   (`acpmux daemon enroll --person-key-fd 0`, `daemon/provision.rs`); non-dumpable, peer uid
//!   0 only, replier checked first. One daemon (acpmux.service) owns the home; no restarts.
//!
//! After enrollment the key never crosses a socket (cx-fcaq: squatters). Each unix or proven
//! LocalApp connection's FIRST request must be `initialize`, returning
//! `_meta.acpmux.personChallenge` `{nonce, connection, reprove: true}`; any later one may be
//! `_acpmux/person_prove {proof}` (at most [`PROVES_PER_CONNECTION`], so a pane re-proves to a
//! restarted daemon in place), proof = hex HMAC-SHA256(key, "acpmux-person-v1" 0 transport 0
//! nonce 0 connection id), transport `unix`|`app` ([`person_proof`]), constant-time. A match is
//! the person from that request on; a prove no key answers yet waits for one or the close
//! ([`PersonGate::proves_when_keyed`]), so no ordering or clock matters. Relayed proofs are
//! worthless; `personKey` is stripped unread; Web and Peer are never the person. The app checks
//! the server's signature (DEV: path) first and makes a new key per daemon.
//!
//! Relayed allow (cx-0q7o, #13742 D16) from a non-person connection (peer daemon, remote
//! cmux-tui): `_acpmux/permission_pending` carries a per-prompt `decisionNonce` and per-run
//! `personInstance`; an allow counts only with `_meta.acpmux.decisionNonce` and `personDecision`
//! = hex HMAC-SHA256(key, "acpmux-person-decision-v1" 0 instance 0 session 0 permission 0
//! option 0 nonce) ([`decision_proof`]). The counting answer spends the nonce under the prompt's
//! lock as it takes it (refusals spend nothing; one racer wins); a store ([`SPENT_LIMIT`],
//! [`SPENT_TTL`]) refuses reuse. Adopted prompts get new nonces (`permission_reissued`).
//! Question answers need [`decision_answers_proof`]; group allows, policies, rules and modes
//! never relay, except one chat's policy raise ([`policy_grant`]). Keyed daemons are
//! non-dumpable (`daemon.rs`).
//!
//! A non-person group one-time allow (peer routes, `mac_approvers.rs`) needs
//! `_meta.acpmux.approverDecisions`: for EVERY pending member at `revision`, `{decisionNonce,
//! approverDecision}`, an enrolled Mac's (not phone's) signature over its one-time allow, plain
//! tool asks only (`mac_approvers::may_allow`). Any bad or missing entry refuses all; all verify
//! and spend together under the prompt lock and one Mac-set hold (`Hub::respond_permission_group`,
//! `PersonGate::macs_spend`), so a revocation never splits it. `allow_chat` stays the person's;
//! non-person reads show `macAllowOnce: true` beside `allowRefused`.
//!
//! Through a peer (slice 2a, 2b) a mirror forwards every answer; the peer decides, counting hops
//! (`server/peer_forward.rs`). Non-person `answeredBy` needs a counting proof. `initialize` and
//! `_acpmux/status` name `personInstance`; status says `personKey`. `_acpmux/person_holds
//! {nonce}` (slice 2c, unix only, 8 per connection) answers HMAC(key, "acpmux-person-holds-v1" 0
//! instance 0 nonce), so the app checks the daemon holds ITS key. `daemon start --person-key-fd
//! 0` gets the key over a socket pair only once non-dumpable.
//!
//! [`Hub::person_check`] runs on every request first. A non-person may read, deny, cancel and
//! narrow, never allow without a counting proof or signature, nor widen (non-ask/deny-all
//! policy, daemon/family/preset defaults, auto-approve rules, unlisted modes, spawn env): it
//! gets [`REASON`], nothing changes. Off-by-default exception
//! (`agents.subsessions.answerQuestions`): a proven caller (a) may answer its subsession's
//! question, nothing else ([`Answerer`] `ancestor`, `answeredBy`, `hub/subsession_answer.rs`).
//!
//! A non-person non-asking start mode (`_meta.acpmux.mode`, preset `mode`) needs one of:
//! - (a) Inherit: the caller session runs that mode on the same family. Each harness gets
//!   `ACPMUX_SESSION_TOKEN` = hex HMAC-SHA256(run secret, "acpmux-caller-session-v1" 0 session
//!   id) ([`caller_token`]). A unix connection whose FIRST request, `initialize`, carries a
//!   matching `_meta.acpmux.callerSession {sessionId, token}` is that session for life
//!   ([`take_caller`]); elsewhere it is stripped, `parentSessionId` counts for nothing; mode read
//!   at request time. Never Peer or Web. `ACPMUX_SESSION_TOKEN_SOCKET` limits the CLI to this
//!   socket ([`caller_env`], `client.rs`); no layered env may set either; adoption:
//!   `adopted_callers`; earlier runs: `caller_registry.rs`.
//! - Adopts never get one: a live session (`hub/adoption.rs`, `ifLive: "open"`) only the person
//!   widens.
//! - (b) Approved preset: `_acpmux/presets {name, approveMode: true}` stores `modeApproval`, sha256
//!   of the contents (`Preset::approval_digest`); counts while it matches, for its own mode, with
//!   no other harness, adoption, or request model, effort, policy, route or env (folder ok).
//!   Resolve and spawn digests must both match (`hub/start_gate/preset_bind.rs`), recorded only
//!   by a cold start under the spawn lock; never pooled. Other contents later start in the
//!   harness's mode. Content-bound, so any edit path drops it. Non-person `approveMode: true` or
//!   non-asking preset `mode` is refused.
//! - (e) Start level (cmux#37392): a plain start naming its harness's full-access mode, when a
//!   mode-less start gets there (`agents.defaultPermissionMode`, `sessions.allowFullAccess`), is
//!   fine (`Hub::plain_start_is`, `Hub::plain_session_is`); a proven caller must run full access,
//!   cmux's mark passes only from cmux's. A Chief's `--mode bypassPermissions` was refused before.
//! - (d) The refusal ([`mode_person_required`]) names cmux NEXT on this host ([`host_label`]) or
//!   the preset; `error.data` has `host`, `mode`, `preset`. Web and peers never get the host.
//! - (c) A peer's `_acpmux/permission_pending` reaches non-attached watchers (`hub/peers.rs`);
//!   answers go to the peer. Proofs cover ids, not text, so relay only for the peer's own
//!   sessions, in the run it named (not ours nor another peer's), to unix and app watchers only.
//!   Residual: a peer can name a third daemon's run; the app must refuse proving a `via: "peer"`
//!   prompt of a daemon it enrolled directly (follow-up).
//!
//! Default start mode (`hub/start_mode.rs`, cx-wx93i): no `mode` starts in
//! `defaultPermissionMode` / `agents.defaultPermissionMode`, else full access, for non-Web
//! origins; a proven asking caller's chats keep the harness's mode (`Hub::keeps_harness_mode`).
//! Presets, folder profiles, adoptions and argv-pinned profiles keep it too, except a mode-less
//! built-in Chief subagent preset (`start_mode.rs` `plain_for_mode`, cmux#27847).
//!
//! Also person-only: rule changes under a non-asking policy, removing stored family or preset
//! policies, the `handoffKey` tag (`handoff/ops.rs`), unhandled session methods
//! ([`harness_forward_check`]).
//!
//! Residual risks:
//! - Remote (cx-0q7o): a same-user agent that can write the home or binary captures the key on
//!   restart; it already has that power, for one run.
//! - Cloud (slice 2d): the key arrives via backend and VM provider (trusted root) on stdin;
//!   agents' passwordless sudo can read it from memory, valid for that run and machine. See
//!   docs/security/threat-model.md "Remote approvals (acpmux person key)".
//! - Same-uid writes to config.json, profiles or store; unkeyed `modeApproval` self-approves.
//! - Approval covers the `harness` name; `_acpmux/defaults` `prefer` or `_acpmux/harness/add`
//!   can repoint it.
//! - The person's no-ask pick on a preset session survives a preset change.
//! - Open to the unix socket: `_acpmux/harness/add`, `_acpmux/defaults` `prefer`, preset
//!   `harness`, `args`, `acp.trust.set`, `_acpmux/harness_enable`, `_acpmux/import`.
//! - Caller tokens are readable from the environment (`/proc/<pid>/environ`, `ps -E`,
//!   `KERN_PROCARGS2`) but grant only that session's mode; peer-pid binding is later.
//! - Tokens outlive their run with the host (`caller-tokens.json` digests, `caller_registry.rs`).
//! - `session/new` with a wider `policy` is open to the socket (predates this); proven
//!   sub-full-access callers name none wider (`full_access_children.rs`).
//! - Open (cx-wx93i): with full access the default, unproven unix clients (`acpmux new`, a
//!   tokenless agent) get full access; `standard` or `ask` closes it today.
//! - DEV: a same-uid process starting the unsigned daemon first holds the person until handoff.

use super::*;

pub use super::start_gate::{
    CALLER_ENV_KEYS, CALLER_FIELD, CALLER_SOCKET_ENV, CALLER_TOKEN_ENV, START_MODE_FIELD,
    StartMode, caller_env, caller_proves, caller_token, host_label, mode_person_required,
    take_caller,
};
use cmux_json::JsonSet as _;

/// Old `initialize` key, ignored.
pub const KEY_FIELD: &str = "personKey";
/// The challenge in a local connection's `initialize` result (`_meta.acpmux`).
pub const CHALLENGE_FIELD: &str = "personChallenge";
/// `error.data.reason` of a `_acpmux/person_prove` that proves nothing.
pub const PROOF_REFUSED: &str = "person.proof_refused";
/// `error.data.reason` of a refused allow or grant.
pub const REASON: &str = "permission.person_required";
/// `person_enroll`: can't verify the app; holds another unsigned launch's key.
pub const ENROLL_UNAVAILABLE: &str = "person.enroll_unavailable";
/// `person_enroll`: not the signed app.
pub const ENROLL_REFUSED: &str = "person.enroll_refused";

/// `answeredBy` of `permission_respond`; slot moves it to
/// `permission_decision`, hidden from the agent.
pub const ANSWERED_BY_FIELD: &str = "answeredBy";
pub(crate) const ANSWERED_BY_SLOT: &str = "_acpmuxAnsweredBy";

/// `answeredBy` (cx-aocz): `{device, feedItem}`, set only by the person
/// (audit only). Each 1-128 of `[A-Za-z0-9_.:-]`; no others.
pub fn answered_by(params: &Value) -> Result<Option<Value>, RpcError> {
    let Some(v) =
        params.pointer(&format!("/_meta/acpmux/{ANSWERED_BY_FIELD}")).filter(|v| !v.is_null())
    else {
        return Ok(None);
    };
    let bad = || {
        RpcError::invalid_params(
            "answeredBy must be {device, feedItem}: 1 to 128 of [A-Za-z0-9_.:-] each",
        )
    };
    let o = v.as_object().ok_or_else(bad)?;
    let ok = |s: &str| {
        (1..=128).contains(&s.len())
            && s.bytes()
                .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'.' | b':' | b'-'))
    };
    if o.len() != 2 {
        return Err(bad());
    }
    for key in ["device", "feedItem"] {
        if !o.get(key).and_then(Value::as_str).is_some_and(ok) {
            return Err(bad());
        }
    }
    Ok(Some(v.clone()))
}

/// All a non-person client may set; exact names only. Also the
/// remote guard's Web rule.
pub(crate) const ASKING_POLICIES: &[&str] = &["ask", "deny-all"];

/// `_meta.acpmux` field of a relayed allow: the prompt's decision nonce.
pub const DECISION_NONCE_FIELD: &str = "decisionNonce";
/// `_meta.acpmux` field of a relayed allow: the person's decision proof.
pub const DECISION_FIELD: &str = "personDecision";
/// `error.data.reason` of `_acpmux/person_holds` on a daemon without a key.
pub const NO_KEY: &str = "person.no_key";
/// `error.data.reason` of `_acpmux/person_holds` past its per-connection limit.
pub const HOLDS_LIMIT: &str = "person.holds_limit";
/// Per connection; not a security bound (own HMAC domain).
pub const HOLDS_PER_CONNECTION: u32 = 8;
/// Not a security bound (HMAC binds nonce, id). Stops a pending
/// [`PersonGate::proves_when_keyed`] per request.
pub const PROVES_PER_CONNECTION: u32 = 8;
/// `personChallenge.reprove`: `person_prove` any time, so a late key
/// proves again without reconnecting.
pub const REPROVE_FIELD: &str = "reprove";

/// At most this many spent decision nonces are kept.
pub const SPENT_LIMIT: usize = 4096;
/// A spent decision nonce is kept this long.
pub const SPENT_TTL: std::time::Duration = std::time::Duration::from_secs(24 * 60 * 60);

/// For `Hub::respond_permission`: person or not, and the proof
/// (`decisionNonce`, `personDecision`).
#[derive(Clone, Copy, Debug, Default)]
pub struct Answerer<'a> {
    pub person: bool,
    pub decision: Option<(&'a str, &'a str)>,
    /// A phone's signed decision (`approvers.rs`), with its `decisionNonce`.
    pub approver: Option<(&'a str, &'a Value)>,
    /// Answering ancestor; set by the hub only.
    pub(crate) ancestor: Option<&'a str>,
    /// Fence (`subsession_answer.rs`) for a win.
    pub(crate) fence: Option<&'a crate::agent::Fence>,
    /// `answeredBy` author; proves nothing.
    pub author: Option<&'a crate::author::Author>,
    /// Handshake device (`remote_guard.rs` `sending_device`), for
    /// D13 (`Hub::local_claude_refusal`).
    pub device: Option<&'a str>,
}

impl<'a> Answerer<'a> {
    /// The answerer of a `permission_respond` with `params`.
    pub fn of(person: bool, params: &'a Value) -> Self {
        let meta = params.pointer("/_meta/acpmux");
        let field = |f: &str| meta.and_then(|m| m.get(f)).and_then(Value::as_str);
        let decision = match (field(DECISION_NONCE_FIELD), field(DECISION_FIELD)) {
            (Some(nonce), Some(proof)) => Some((nonce, proof)),
            _ => None,
        };
        let approver = match (
            field(DECISION_NONCE_FIELD),
            meta.and_then(|m| m.get(super::approvers::DECISION_FIELD)).filter(|v| v.is_object()),
        ) {
            (Some(nonce), Some(signed)) => Some((nonce, signed)),
            _ => None,
        };
        Self { person, decision, approver, ancestor: None, fence: None, author: None, device: None }
    }
}

/// What the request check decided for a request that may go on.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PersonVerdict {
    /// Handle it as usual.
    Handle,
    /// Peer's prompt: forward it; the peer decides.
    PeerOnly,
}

/// This launch's person key, once the app gave it.
#[derive(Default)]
pub struct PersonGate {
    key: StdMutex<Option<String>>,
    /// Each new key rechecks [`PersonGate::proves_when_keyed`].
    keyed: tokio::sync::Notify,
    /// Set by `--person-key-fd`: a running unsigned daemon takes no other.
    from_spawn: AtomicBool,
    /// This daemon run's id, which a decision proof binds.
    instance: std::sync::OnceLock<String>,
    /// Decision nonces that counted once, with when.
    spent: StdMutex<std::collections::VecDeque<(String, std::time::Instant)>>,
    /// Remote apps' policy-raise challenges.
    policy_challenges: StdMutex<std::collections::VecDeque<policy_grant::Challenge>>,
    /// The person's phones that may allow with a signature (`approvers.rs`).
    pub approvers: super::approvers::ApproverSet,
    /// The Macs whose app may allow here over the peer link (`mac_approvers.rs`).
    pub macs: super::mac_approvers::MacApprovers,
    /// App workspace folders (`workspace_roots_set`, memory only):
    /// Web may start there (`remote_guard::web_roots`).
    pub workspace_roots: StdMutex<Vec<String>>,
    /// Browser sidebar source (`browser_workspace_source_set`, memory only).
    pub(crate) browser_workspaces: crate::server::browser_workspaces::Sources,
    /// Last new-chat picks (`new_chat_picks_set`, memory); `harnesses` `lastPicks`.
    pub new_chat_picks: StdMutex<Option<Value>>,
}

/// At most this many folders in the new-chat picks (the app keeps 50).
pub const MAX_PICK_FOLDERS: usize = 64;

/// At most this many workspace roots.
pub const MAX_WORKSPACE_ROOTS: usize = 256;

impl PersonGate {
    /// Person only: replaces the roots; absolute, no control chars.
    pub fn set_workspace_roots(&self, params: &Value) -> Result<Value, RpcError> {
        let list = params
            .get("roots")
            .and_then(Value::as_array)
            .ok_or_else(|| RpcError::invalid_params("roots must be a list of absolute folders"))?;
        if list.len() > MAX_WORKSPACE_ROOTS {
            return Err(RpcError::invalid_params(format!("at most {MAX_WORKSPACE_ROOTS} roots")));
        }
        let mut roots = Vec::with_capacity(list.len());
        for root in list {
            let root = root
                .as_str()
                .filter(|r| {
                    r.starts_with('/') && !r.chars().any(char::is_control) && r.len() <= 4096
                })
                .ok_or_else(|| RpcError::invalid_params("each root is an absolute folder"))?;
            if !roots.iter().any(|r: &String| r == root) {
                roots.push(root.to_owned());
            }
        }
        let count = roots.len();
        *self.workspace_roots.lock().unwrap_or_else(std::sync::PoisonError::into_inner) = roots;
        Ok(serde_json::json!({"count": count}))
    }

    /// Person only: replaces the last picks. Short ids, absolute folders;
    /// one bad entry refuses all.
    pub fn set_new_chat_picks(&self, params: &Value) -> Result<Value, RpcError> {
        let bad = |what: &str| RpcError::invalid_params(format!("new chat picks: {what}"));
        let ident = |v: Option<&Value>, max: usize| {
            v.and_then(Value::as_str)
                .filter(|s| !s.is_empty() && s.len() <= max && !s.chars().any(char::is_control))
                .map(str::to_owned)
        };
        let pick = |v: &Value| -> Option<Value> {
            Some(serde_json::json!({
                "harness": ident(v.get("harness"), 128)?,
                "model": ident(v.get("model"), 256)?,
            }))
        };
        let mut out = serde_json::Map::new();
        if let Some(agent) = params.get("lastAgent").filter(|v| !v.is_null()) {
            out.insert(
                "lastAgent".into(),
                ident(Some(agent), 128).ok_or_else(|| bad("lastAgent"))?.into(),
            );
        }
        if let Some(global) = params.get("global").filter(|v| !v.is_null()) {
            out.insert("global".into(), pick(global).ok_or_else(|| bad("global"))?);
        }
        let folders = params.get("folders").and_then(Value::as_array).cloned().unwrap_or_default();
        if folders.len() > MAX_PICK_FOLDERS {
            return Err(bad(&format!("at most {MAX_PICK_FOLDERS} folders")));
        }
        let mut kept = Vec::with_capacity(folders.len());
        for f in &folders {
            let folder = ident(f.get("folder"), 4096)
                .filter(|p| p.starts_with('/'))
                .ok_or_else(|| bad("each folder is absolute"))?;
            let mut row =
                pick(f).ok_or_else(|| bad("each folder pick names a harness and a model"))?;
            row.set("folder", folder.into());
            kept.push(row);
        }
        out.insert("folders".into(), Value::Array(kept));
        let count = out.get("folders").and_then(Value::as_array).map_or(0, Vec::len);
        *self.new_chat_picks.lock().unwrap_or_else(std::sync::PoisonError::into_inner) =
            Some(Value::Object(out));
        Ok(serde_json::json!({"count": count}))
    }

    /// The new-chat picks the person's app last set.
    pub fn new_chat_picks(&self) -> Option<Value> {
        self.new_chat_picks.lock().unwrap_or_else(std::sync::PoisonError::into_inner).clone()
    }

    /// The workspace folders the person's app last set.
    pub fn workspace_roots(&self) -> Vec<String> {
        self.workspace_roots.lock().unwrap_or_else(std::sync::PoisonError::into_inner).clone()
    }

    /// `_acpmux/person_holds`: lowercase hex
    /// HMAC-SHA256(key, "acpmux-person-holds-v1" 0 instance 0 nonce), None
    /// without a key. Own domain: never a decision or connection proof.
    pub fn holds(&self, nonce: &str) -> Option<String> {
        let key = self.key.lock().unwrap_or_else(std::sync::PoisonError::into_inner).clone()?;
        let key = cmux_local_auth::frontend_proof::unhex::<32>(&key)?;
        let mut message = b"acpmux-person-holds-v1".to_vec();
        for part in [self.instance(), nonce] {
            message.push(0);
            message.extend_from_slice(part.as_bytes());
        }
        Some(cmux_local_auth::frontend_proof::hex(&cmux_local_auth::frontend_proof::hmac_sha256(
            &key, &message,
        )))
    }

    /// Whether this daemon run holds a person key (never the key itself).
    pub fn has_key(&self) -> bool {
        self.key.lock().unwrap_or_else(std::sync::PoisonError::into_inner).is_some()
    }

    /// This daemon run's id (16 random bytes, lowercase hex).
    pub fn instance(&self) -> &str {
        self.instance.get_or_init(|| new_nonce()[..32].to_owned())
    }

    /// Person's proof for this prompt, option, nonce, run (constant time),
    /// nonce unspent; [`Self::spend_decision`] spends.
    #[allow(clippy::too_many_arguments)]
    pub fn decision_proves(
        &self,
        session: &str,
        permission: &str,
        option: &str,
        nonce: &str,
        answers: Option<&Value>,
        annotations: Option<&Value>,
        proof: &str,
    ) -> bool {
        let key = self.key.lock().unwrap_or_else(std::sync::PoisonError::into_inner).clone();
        let instance = self.instance();
        let annotations = annotations.filter(|a| !a.is_null());
        let Some(expected) = key.and_then(|k| match answers.filter(|a| !a.is_null()) {
            // Annotations go only with answers: no proof covers them alone.
            None if annotations.is_some() => None,
            None => decision_proof(&k, instance, session, permission, option, nonce),
            Some(a) => decision_answers_proof(
                &k,
                instance,
                session,
                permission,
                option,
                nonce,
                a,
                annotations,
            ),
        }) else {
            return false;
        };
        cmux_local_auth::tokens_match(proof, &expected) && !self.spent(nonce)
    }

    /// Unexpired phone/Mac (`mac_approvers.rs`) signature for this
    /// `request`, option, answers; unspent nonce; spends nothing.
    #[allow(clippy::too_many_arguments)]
    pub fn approver_proves(
        &self,
        session: &str,
        permission: &str,
        request: &Value,
        option: &str,
        nonce: &str,
        answers: Option<&Value>,
        signed: &Value,
    ) -> bool {
        let now = super::approvers::unix_now();
        let instance = self.instance();
        (self
            .approvers
            .verifies(instance, session, permission, option, nonce, answers, signed, now)
            || self.macs.verifies_then(
                instance,
                session,
                permission,
                request,
                option,
                nonce,
                answers,
                signed,
                now,
                || true,
            ))
            && !self.spent(nonce)
    }

    /// Proves and spends while enrolled (`verifies_then` of
    /// `ApproverSet`/`MacApprovers`): revocation stops it. Under prompt lock.
    #[allow(clippy::too_many_arguments)]
    pub fn approver_spends(
        &self,
        session: &str,
        permission: &str,
        request: &Value,
        option: &str,
        nonce: &str,
        answers: Option<&Value>,
        signed: &Value,
    ) -> bool {
        let now = super::approvers::unix_now();
        let instance = self.instance();
        self.approvers.verifies_then(
            instance,
            session,
            permission,
            option,
            nonce,
            answers,
            signed,
            now,
            || self.spend_decision(nonce),
        ) || self.macs.verifies_then(
            instance,
            session,
            permission,
            request,
            option,
            nonce,
            answers,
            signed,
            now,
            || self.spend_decision(nonce),
        )
    }

    fn spent(&self, nonce: &str) -> bool {
        self.spent
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .iter()
            .any(|(n, _)| n == nonce)
    }

    /// False if already spent. Under the prompt's lock.
    pub fn spend_decision(&self, nonce: &str) -> bool {
        self.spend_decisions(&[nonce])
    }

    /// All or none; false if one is spent or repeated. Under the prompts' lock.
    pub fn spend_decisions(&self, nonces: &[&str]) -> bool {
        let mut spent = self.spent.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let now = std::time::Instant::now();
        while spent.front().is_some_and(|(_, at)| now.duration_since(*at) > SPENT_TTL) {
            spent.pop_front();
        }
        let fresh = nonces.iter().enumerate().all(|(i, nonce)| {
            !nonces.get(..i).unwrap_or_default().contains(nonce)
                && !spent.iter().any(|(n, _)| n == nonce)
        });
        if nonces.is_empty() || !fresh {
            return false;
        }
        for nonce in nonces {
            if spent.len() >= SPENT_LIMIT {
                spent.pop_front();
            }
            spent.push_back(((*nonce).to_owned(), now));
        }
        true
    }

    /// Non-person group allow-once (`permission_groups.rs`): all `proofs`
    /// enrolled-Mac signatures of members, unspent (phones' can't pass
    /// `mac_approvers::may_allow`). Spends nothing.
    pub fn macs_prove(&self, session: &str, proofs: &[super::mac_approvers::MacProof<'_>]) -> bool {
        let now = super::approvers::unix_now();
        self.macs.all_verify_then(self.instance(), session, proofs, now, || {
            proofs.iter().all(|p| !self.spent(p.nonce))
        })
    }

    /// [`Self::macs_prove`], spending all nonces under one Mac-set lock hold
    /// (`all_verify_then`): a revocation lands before or after it. Lock
    /// order: prompts', Mac set's, spent store.
    pub fn macs_spend(&self, session: &str, proofs: &[super::mac_approvers::MacProof<'_>]) -> bool {
        let now = super::approvers::unix_now();
        let nonces: Vec<&str> = proofs.iter().map(|p| p.nonce).collect();
        self.macs.all_verify_then(self.instance(), session, proofs, now, || {
            self.spend_decisions(&nonces)
        })
    }

    /// The key the app passed on `--person-key-fd` (unsigned daemon only).
    pub fn install_spawn_key(&self, key: &str) -> Result<(), String> {
        if !valid_key(key) {
            return Err("the person key must be 64 lowercase hex characters".into());
        }
        let mut slot = self.key.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        if slot.is_some() {
            return Err("this daemon already has a person key".into());
        }
        *slot = Some(key.to_owned());
        drop(slot);
        self.from_spawn.store(true, Ordering::SeqCst);
        self.keyed.notify_waiters();
        Ok(())
    }

    /// Key from the VM provisioning exec (`daemon/provision.rs`); caller checked the
    /// provisioner is root (we're not) and we're unsigned. Replaces any held key: the
    /// exec could restart us anyway. Earlier proofs stand; new ones need this key.
    pub fn provision(&self, key: &str) -> Result<Value, RpcError> {
        if !valid_key(key) {
            return Err(RpcError::invalid_params("key must be 64 lowercase hex characters"));
        }
        *self.key.lock().unwrap_or_else(std::sync::PoisonError::into_inner) = Some(key.to_owned());
        self.from_spawn.store(true, Ordering::SeqCst);
        self.keyed.notify_waiters();
        Ok(json!({"enrolled": true, "via": "provisioner", "personInstance": self.instance()}))
    }

    /// Checks against the current key, constant time.
    pub fn proves(&self, transport: &str, nonce: &str, connection: &str, proof: &str) -> bool {
        let key = self.key.lock().unwrap_or_else(std::sync::PoisonError::into_inner).clone();
        key.and_then(|k| person_proof(&k, transport, nonce, connection))
            .is_some_and(|expected| cmux_local_auth::tokens_match(proof, &expected))
    }

    /// [`PersonGate::proves`] by key, not clock: after a restart, the app's
    /// `person_enroll` may follow a pane's proof or replace the key.
    /// Rechecked per new key; true on a match, never false; ends at connection
    /// close ([`Conn::settle_prove`](crate::server)). Leo, 2026-11-22:
    /// "surely we can think of better fixes than random timing".
    pub async fn proves_when_keyed(
        &self,
        transport: &str,
        nonce: &str,
        connection: &str,
        proof: &str,
    ) {
        loop {
            let keyed = self.keyed.notified();
            tokio::pin!(keyed);
            // Before the check: no key is missed.
            keyed.as_mut().enable();
            if self.proves(transport, nonce, connection, proof) {
                return;
            }
            keyed.await;
        }
    }

    /// Whether `presented` is this launch's key (constant time).
    pub fn matches(&self, presented: &str) -> bool {
        self.key
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .as_deref()
            .is_some_and(|k| valid_key(presented) && cmux_local_auth::tokens_match(presented, k))
    }

    /// From the proved signed app (`app_verified`); unsigned: must be the spawn key.
    pub fn enroll(&self, key: &str, app_verified: bool) -> Result<Value, RpcError> {
        if !valid_key(key) {
            return Err(RpcError::invalid_params("key must be 64 lowercase hex characters"));
        }
        if app_verified {
            *self.key.lock().unwrap_or_else(std::sync::PoisonError::into_inner) =
                Some(key.to_owned());
            self.keyed.notify_waiters();
            return Ok(json!({"enrolled": true, "via": "signature"}));
        }
        if self.from_spawn.load(Ordering::SeqCst) && self.matches(key) {
            return Ok(json!({"enrolled": true, "via": "spawn"}));
        }
        Err(RpcError::new(
            -32000,
            "this daemon cannot verify the app and has another person key: start a new daemon with this key",
        )
        .with_data(json!({"reason": ENROLL_UNAVAILABLE})))
    }
}

pub use crate::person_proof::{TRANSPORT_APP, TRANSPORT_UNIX, person_proof, valid_key};

mod decision_answers;
pub mod policy_grant;
pub use decision_answers::decision_answers_proof;
pub use policy_grant::policy_proof;
/// The bytes a decision proof covers.
fn decision_message(parts: [&str; 5]) -> Vec<u8> {
    let mut message = b"acpmux-person-decision-v1".to_vec();
    for part in parts {
        message.push(0);
        message.extend_from_slice(part.as_bytes());
    }
    message
}

/// The person's hex decision proof; None if `key` isn't a person key.
pub fn decision_proof(
    key: &str,
    instance: &str,
    session: &str,
    permission: &str,
    option: &str,
    nonce: &str,
) -> Option<String> {
    let key = cmux_local_auth::frontend_proof::unhex::<32>(key).filter(|_| valid_key(key))?;
    Some(cmux_local_auth::frontend_proof::hex(&cmux_local_auth::frontend_proof::hmac_sha256(
        &key,
        &decision_message([instance, session, permission, option, nonce]),
    )))
}

pub use crate::person_tokens::new_nonce;

/// The declared refusal.
pub fn person_required(what: &str) -> RpcError {
    RpcError::new(
        -32000,
        format!(
            "approve this on the Mac app: {what} is accepted only from the cmux app, never from the CLI, a script or an agent"
        ),
    )
    .with_data(json!({"reason": REASON}))
}

/// Remove the key from a first `initialize`'s params and return it.
pub fn take_key(params: &mut Value) -> Option<String> {
    params
        .pointer_mut("/_meta/acpmux")
        .and_then(Value::as_object_mut)
        .and_then(|m| m.remove(KEY_FIELD))
        .and_then(|v| v.as_str().map(str::to_owned))
}

/// None, or only `autoDeny`/`ask` lists and `default` `ask`/`deny`; nothing else.
pub(crate) fn rules_cannot_auto_approve(rules: Option<&Value>) -> bool {
    let Some(rules) = rules.filter(|r| !r.is_null()) else { return true };
    let Some(obj) = rules.as_object() else { return false };
    obj.iter().all(|(k, v)| match k.as_str() {
        "autoApprove" => match v {
            Value::Null => true,
            Value::Array(a) => a.is_empty(),
            Value::Object(o) => o.is_empty(),
            _ => false,
        },
        "autoDeny" | "ask" => v.is_null() || v.is_array(),
        "default" => v.is_null() || matches!(v.as_str(), Some("ask" | "deny")),
        _ => false,
    })
}

/// Whether `policy` asks before anything runs (ask, deny-all).
pub(crate) fn asks(policy: PermissionPolicy) -> bool {
    matches!(policy, PermissionPolicy::Ask | PermissionPolicy::DenyAll)
}

/// How much a policy runs unasked; higher is wider.
pub(crate) fn breadth(policy: PermissionPolicy) -> u8 {
    match policy {
        PermissionPolicy::DenyAll => 0,
        PermissionPolicy::Ask => 1,
        PermissionPolicy::ApproveReads | PermissionPolicy::Review => 2,
        PermissionPolicy::ApproveEdits => 3,
        PermissionPolicy::ApproveAll => 4,
    }
}

/// Harness catch-all (`server/requests.rs`): an extension method may stop
/// asking, so person only.
pub fn harness_forward_check(person: bool, m: &str) -> Result<(), RpcError> {
    if person {
        Ok(())
    } else {
        Err(person_required(&format!("{m}, a harness method acpmux does not handle,")))
    }
}

/// Absent or null: nothing is set. Present: one of the asking policies.
pub(crate) fn asking_policy_value(v: Option<&Value>) -> bool {
    match v {
        None | Some(Value::Null) => true,
        Some(Value::String(p)) => ASKING_POLICIES.contains(&p.as_str()),
        Some(_) => false,
    }
}

impl Hub {
    /// One person check (module docs). `person`: has this launch's key.
    /// `remote_authenticated`: Web-ruled, credentialed (`server/conn_auth.rs`); any
    /// Codex mode (Lawrence, 2026-10-13; `Hub::any_mode_for_web`).
    /// Unix socket: person for non-asking modes. `caller`: proved session
    /// (module docs, (a)), never from the request. `starts_modes`: `session/new`
    /// keeps its mode (Web, peer settle to asking: `server/remote_guard.rs`).
    pub async fn person_check(
        &self,
        person: bool,
        remote_authenticated: bool,
        caller: Option<&str>,
        starts_modes: bool,
        m: &str,
        params: &Value,
    ) -> Result<PersonVerdict, RpcError> {
        if person {
            return Ok(PersonVerdict::Handle);
        }
        if m == method::MUX_PERMISSION_RESPOND && self.is_peer_session(params) {
            // Peer's prompt: the peer alone decides (own key, rules) and gets the
            // whole request (slice 2b).
            return Ok(PersonVerdict::PeerOnly);
        }
        self.person_check_local(remote_authenticated, caller, starts_modes, m, params)
            .await
            .map(|()| PersonVerdict::Handle)
    }

    /// `person_check` for a request this daemon handles itself.
    async fn person_check_local(
        &self,
        remote_authenticated: bool,
        caller: Option<&str>,
        starts_modes: bool,
        m: &str,
        params: &Value,
    ) -> Result<(), RpcError> {
        match m {
            method::SESSION_NEW if starts_modes => {
                self.named_policy_check(caller, params).await?;
                self.session_new_check(caller, params).await
            }
            // Who may sign an allow is the person's own choice (`approvers.rs`).
            method::MUX_APPROVERS_SET | method::MUX_APPROVERS => {
                Err(person_required("changing or reading trusted approvers"))
            }
            // `host enroll` key, `mac_approvers.rs`.
            method::MUX_MAC_APPROVER_SET => Err(person_required("setting this Mac's approver key")),
            // Which folders a remote connection may start sessions in.
            method::MUX_WORKSPACE_ROOTS_SET => {
                Err(person_required("changing the workspace folders"))
            }
            method::MUX_NEW_CHAT_PICKS_SET => Err(person_required("changing the new chat picks")),
            method::MUX_PROMPTS_SAVE | method::MUX_PROMPTS_DELETE => {
                Err(person_required("changing saved prompts"))
            }
            method::MUX_STASH_LIST
            | method::MUX_STASH_PUSH
            | method::MUX_STASH_GET
            | method::MUX_STASH_DROP
            | method::MUX_STASH_MOVE => Err(person_required("the composer's stashed drafts")),
            method::MUX_PERMISSION_RESPOND => {
                // Already answered: a no-op (`permission_settled.rs`).
                if self.permission_settled(params) {
                    return Ok(());
                }
                let option = params.get("optionId").filter(|v| !v.is_null());
                // Phone-signed answer, never with `answeredBy`.
                if option.is_some_and(|o| self.approver_decided(params, o))
                    && params
                        .pointer(&format!("/_meta/acpmux/{ANSWERED_BY_FIELD}"))
                        .is_none_or(Value::is_null)
                {
                    return Ok(());
                }
                let proved = option.is_some_and(|o| self.person_decided(params, o));
                // `answeredBy`: the person or their proof (cx-0q7o).
                if !proved
                    && params
                        .pointer(&format!("/_meta/acpmux/{ANSWERED_BY_FIELD}"))
                        .is_some_and(|v| !v.is_null())
                {
                    return Err(person_required("answeredBy"));
                }
                // No option: a cancel.
                let Some(option) = option else {
                    return Ok(());
                };
                if proved || self.option_rejects(params, option) {
                    Ok(())
                } else {
                    Err(person_required("allowing a permission"))
                }
            }
            method::MUX_PERMISSION_GROUP_RESPOND => match params["decision"].as_str() {
                Some("deny") => Ok(()),
                // Approver-signed allow-once of all members; the answer spends it.
                Some("allow_once") if self.approver_allows_group(params) => Ok(()),
                _ => Err(person_required("allowing a permission group")),
            },
            method::MUX_SET_POLICY | "_acpmux/set_default_policy" => {
                if asking_policy_value(params.get("policy")) {
                    Ok(())
                } else {
                    Err(person_required("a permission policy other than ask or deny-all"))
                }
            }
            method::MUX_DEFAULTS | method::MUX_PRESETS => {
                let set = params.get("set");
                let env = set.and_then(|s| s.get("env")).is_some_and(|v| match v {
                    Value::Null => false,
                    Value::Object(o) => !o.is_empty(),
                    _ => true,
                });
                if env {
                    return Err(person_required("a spawn env"));
                }
                if !asking_policy_value(set.and_then(|s| s.get("policy"))) {
                    return Err(person_required("a permission policy other than ask or deny-all"));
                }
                if m == method::MUX_PRESETS {
                    self.preset_mode_check(params).await?;
                }
                // Removal exposes the next layer, which may not ask.
                let removes = params.get("clear").and_then(Value::as_bool) == Some(true)
                    || set.and_then(|s| s.get("policy")).is_some_and(Value::is_null);
                if removes && self.stored_policy(m, params).await.is_some() {
                    return Err(person_required("removing a stored permission policy"));
                }
                Ok(())
            }
            method::MUX_SET_RULES => {
                if !rules_cannot_auto_approve(params.get("rules")) {
                    return Err(person_required("a permission rule that could auto-approve"));
                }
                // Non-asking policy: any rule change may widen it.
                let Some(s) =
                    crate::server::session_key(params).ok().and_then(|k| self.resolve(k).ok())
                else {
                    return Ok(());
                };
                let default = self.config.read().await.permission_policy;
                if asks(Self::stored_policy_for(&s, default)) {
                    Ok(())
                } else {
                    Err(person_required(
                        "changing the rules of a session whose policy does not ask",
                    ))
                }
            }
            // Target tag picks the handoff; managers can't lift `agent_hold.rs` holds.
            method::MUX_TAG => {
                let guarded =
                    |k: &str| k == super::handoff::TARGET_TAG || k == super::agent_hold::HOLD_TAG;
                let sets = params
                    .get("set")
                    .and_then(Value::as_object)
                    .is_some_and(|o| o.keys().any(|k| guarded(k)));
                let removes = params
                    .get("remove")
                    .and_then(Value::as_array)
                    .is_some_and(|a| a.iter().any(|v| v.as_str().is_some_and(guarded)));
                if sets || removes {
                    Err(person_required("the handoff target and agent hold tags"))
                } else if self.identity_tag_locked(params) {
                    Err(person_required("changing a manager tag while its chat is taken over"))
                } else {
                    Ok(())
                }
            }
            method::SESSION_SET_MODE | method::SESSION_SET_CONFIG_OPTION => {
                let (id, value) = if m == method::SESSION_SET_MODE {
                    (None, params.get("modeId").and_then(Value::as_str))
                } else {
                    (
                        params.get("configId").and_then(Value::as_str),
                        params.get("value").and_then(Value::as_str),
                    )
                };
                // No approval mode (`web_modes::cli_config_id`), no person; the remote
                // guard still holds Web.
                if id.is_some_and(crate::web_modes::cli_config_id) {
                    return Ok(());
                }
                // Unknown: handler's; peers check their own.
                let Some(s) =
                    crate::server::session_key(params).ok().and_then(|k| self.resolve(k).ok())
                else {
                    return Ok(());
                };
                // The family whose modes the configured harness offers: a launcher profile of
                // Claude Code (`claude-sr2`) asks in Claude's `default` and `plan` too; an agent
                // that only names itself Claude Code does not (`Hub::trusted_mode_family`).
                let family = self.trusted_mode_family(&s.meta());
                // Codex checks tiers; a speed change selects no permission mode.
                if starts_modes
                    && id == Some("fast-mode")
                    && self.any_mode_for_web(&s.meta())
                    && caller.is_none_or(|owner| {
                        owner == s.id || self.subsession_is_ancestor(owner, &s.meta())
                    })
                {
                    return Ok(());
                }
                if remote_authenticated && self.any_mode_for_web(&s.meta()) {
                    return Ok(());
                }
                if self.web_modes().config_value_asks(&family, id, value) {
                    Ok(())
                } else if let (None | Some("mode"), Some(mode)) = (id, value) {
                    // Person's full-access start mode, or Claude's Auto under it
                    // (`start_mode.rs`), not for Web or peer. Or the current asking mode: no
                    // change, no widening (cmux#37392). Never full-access (`trust_wait.rs`
                    // `full_access_by_cmux` would mark it cmux's).
                    let unchanged = crate::web_modes::mode_of(&s.meta()).as_deref() == Some(mode)
                        && !super::start_mode::is_full_access(mode);
                    if starts_modes
                        && (unchanged || self.may_move_without_person(&s.meta(), mode).await)
                    {
                        Ok(())
                    } else {
                        Err(mode_person_required(mode, None, false, starts_modes))
                    }
                } else {
                    Err(person_required("a mode that does not ask"))
                }
            }
            _ => Ok(()),
        }
    }

    /// The named default's or preset's policy a write would remove.
    async fn stored_policy(&self, m: &str, params: &Value) -> Option<PermissionPolicy> {
        let cfg = self.config.read().await;
        if m == method::MUX_DEFAULTS {
            let family = params.get("family").and_then(Value::as_str)?;
            cfg.defaults.get(family).and_then(|d| d.policy)
        } else {
            let name = params.get("name").and_then(Value::as_str)?;
            cfg.presets.get(name).and_then(|p| p.policy)
        }
    }

    /// Peer's session: `server/peer_forward.rs` forwards it (same test); the
    /// peer checks it.
    fn is_peer_session(&self, params: &Value) -> bool {
        crate::server::session_key(params)
            .ok()
            .is_some_and(|k| self.resolve(k).is_err() && self.resolve_remote(k).is_some())
    }

    /// Approver-signed phone answer (`approvers.rs`); rechecked, spent under
    /// the prompt's lock.
    fn approver_decided(&self, params: &Value, option: &Value) -> bool {
        let Some(option) = option.as_str() else { return false };
        let Some((nonce, signed)) = Answerer::of(false, params).approver else { return false };
        let Some(s) = crate::server::session_key(params).ok().and_then(|k| self.resolve(k).ok())
        else {
            return false;
        };
        let Some(pid) = params.get("permissionId").and_then(Value::as_str) else { return false };
        let (pending_nonce, request) = {
            let state = s.permissions.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            let Some(p) = state.pending.get(pid) else { return false };
            (p.decision_nonce.clone(), p.request.clone())
        };
        cmux_local_auth::tokens_match(nonce, &pending_nonce)
            && self.person.approver_proves(
                &s.id,
                pid,
                &request,
                option,
                nonce,
                params.get("answers"),
                signed,
            )
    }

    /// Relayed allow with person's proof incl. answers, annotations (cx-0q7o).
    fn person_decided(&self, params: &Value, option: &Value) -> bool {
        let meta = params.pointer("/_meta/acpmux");
        let field = |f: &str| meta.and_then(|m| m.get(f)).and_then(Value::as_str);
        let (Some(nonce), Some(proof), Some(option)) =
            (field(DECISION_NONCE_FIELD), field(DECISION_FIELD), option.as_str())
        else {
            return false;
        };
        let Some(s) = crate::server::session_key(params).ok().and_then(|k| self.resolve(k).ok())
        else {
            return false;
        };
        let Some(pid) = params.get("permissionId").and_then(Value::as_str) else { return false };
        let pending_nonce = {
            let state = s.permissions.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            let Some(p) = state.pending.get(pid) else { return false };
            p.decision_nonce.clone()
        };
        cmux_local_auth::tokens_match(nonce, &pending_nonce)
            && self.person.decision_proves(
                &s.id,
                pid,
                option,
                nonce,
                params.get("answers"),
                params.get("annotations"),
                proof,
            )
    }

    /// For `Hub::web_answer_check`: (narrows only: cancel or offered reject;
    /// allow proved by the person or an approver). Rechecked under lock.
    pub(crate) fn answer_shape(&self, params: &Value) -> (bool, bool) {
        let Some(option) = params.get("optionId").filter(|v| !v.is_null()) else {
            return (true, false);
        };
        let answered_by = params
            .pointer(&format!("/_meta/acpmux/{ANSWERED_BY_FIELD}"))
            .is_some_and(|v| !v.is_null());
        let proved = self.person_decided(params, option)
            || (!answered_by && self.approver_decided(params, option));
        (self.option_rejects(params, option), proved)
    }

    /// Whether `option` is an offered reject (unknown: no).
    /// Whether the named prompt was answered, no longer pending.
    fn permission_settled(&self, params: &Value) -> bool {
        let Some(s) = crate::server::session_key(params).ok().and_then(|k| self.resolve(k).ok())
        else {
            return false;
        };
        let Some(pid) = params.get("permissionId").and_then(Value::as_str) else { return false };
        let state = s.permissions.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        !state.pending.contains_key(pid) && state.settled.lost(pid).is_some()
    }

    fn option_rejects(&self, params: &Value, option: &Value) -> bool {
        let Some(s) = crate::server::session_key(params).ok().and_then(|k| self.resolve(k).ok())
        else {
            return false;
        };
        let Some(pid) = params.get("permissionId").and_then(Value::as_str) else { return false };
        let state = s.permissions.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let Some(p) = state.pending.get(pid) else { return false };
        let offered: Vec<&Value> = p.request["options"]
            .as_array()
            .into_iter()
            .flatten()
            .filter(|o| o["optionId"] == *option)
            .collect();
        matches!(offered.as_slice(), [one] if matches!(one["kind"].as_str(), Some("reject_once" | "reject_always")))
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "person/provision_tests.rs"]
mod provision_tests;
