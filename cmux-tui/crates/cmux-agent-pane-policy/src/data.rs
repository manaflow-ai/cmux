//! The rules as data (`policy.json`), read once. One file so a second host
//! (the Swift app) can read the same lists; the Swift parity test compares
//! them with AcpmuxPaneMethods.swift.

use serde::Deserialize;
use serde_json::Value;
use std::borrow::Cow;
use std::collections::{BTreeMap, BTreeSet};
use std::sync::OnceLock;

#[cfg(feature = "packed")]
static POLICY_JSON_PACKED: cmux_embed::PackedStr =
    cmux_embed::packed_str!(include_str!("../policy.json"));

/// The policy file's text (inflated on demand when the `packed` feature is enabled).
pub fn policy_json() -> Cow<'static, str> {
    #[cfg(feature = "packed")]
    {
        Cow::Owned(POLICY_JSON_PACKED.inflate())
    }
    #[cfg(not(feature = "packed"))]
    {
        Cow::Borrowed(include_str!("../policy.json"))
    }
}

#[derive(Clone, Copy, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum GestureRule {
    /// Every frame of the method (the user pressed send, picked a mode or an option).
    Always,
    /// Every peer `acp.trust.set`, or a local set that trusts
    /// (`level` not one of `non_trusting_levels`).
    WhenTrusting,
    /// `_acpmux/permission_respond` whose option is not a known deny.
    WhenOptionAllows,
    /// `_acpmux/permission_group_respond` whose `decision` is not `deny`.
    WhenDecisionAllows,
    /// `_acpmux/side_chat` that sends the side chat a first prompt (`prompt`), as
    /// `session/prompt` does.
    WhenPrompting,
}

#[derive(Clone, Debug, Default, Deserialize)]
pub struct KnownParams {
    pub params: BTreeSet<String>,
    pub acpmux: BTreeSet<String>,
}

/// The bounds on a question's answers (Swift `AcpmuxPaneMethods+Answers`,
/// enforced by [`crate::answers::breaks_answers_rule`]): `method`'s `param`
/// is accepted only for a pending question, and only as an object of 1 to
/// `maximum_items` of its item ids, each mapped to a string, a list of at most
/// `maximum_list_strings` strings, or Codex's `{answers: [string]}`; each id
/// and each string is at most `maximum_value_bytes` UTF-8 bytes (per string,
/// never a list's strings together). With the default (a policy that did not
/// parse) the rule refuses every frame that carries `answers`.
#[derive(Clone, Debug, Default, Deserialize)]
pub struct QuestionAnswers {
    pub method: String,
    pub param: String,
    pub maximum_items: usize,
    pub maximum_list_strings: usize,
    pub maximum_value_bytes: usize,
    /// The param of a question's annotations (`{preview?, notes?}` per item).
    pub annotations_param: String,
    pub maximum_annotation_bytes: usize,
}

/// The shape of a reply the host filters itself.
#[derive(Clone, Debug, PartialEq)]
pub enum ReplyShape {
    String,
    /// A JSON `true` or `false` only (Swift's `.bool`).
    Bool,
    /// A finite number, never a boolean (Swift's `.number`).
    Number,
    Object(BTreeMap<String, ReplyShape>),
    List(Box<ReplyShape>),
    /// Only the scheme (`ssh`, `ws`, `wss`) of the URL in the sibling field
    /// named here (Swift's `.scheme(from:)`), so the page learns a peer's
    /// transport without its URL, which can carry a user or a token.
    Scheme(String),
}

impl ReplyShape {
    fn from_json(v: &Value) -> Option<ReplyShape> {
        if v.as_str() == Some("string") {
            return Some(ReplyShape::String);
        }
        if v.as_str() == Some("number") {
            return Some(ReplyShape::Number);
        }
        if v.as_str() == Some("bool") {
            return Some(ReplyShape::Bool);
        }
        let o = v.as_object()?;
        if let Some(source) = o.get("scheme").and_then(Value::as_str) {
            return Some(ReplyShape::Scheme(source.to_owned()));
        }
        if let Some(fields) = o.get("object").and_then(Value::as_object) {
            let fields = fields
                .iter()
                .map(|(k, f)| Some((k.clone(), ReplyShape::from_json(f)?)))
                .collect::<Option<_>>()?;
            return Some(ReplyShape::Object(fields));
        }
        o.get("list").and_then(ReplyShape::from_json).map(|item| ReplyShape::List(Box::new(item)))
    }
}

#[derive(Debug, Default, Deserialize)]
struct Raw {
    pane_origin: String,
    initialize: String,
    requests: BTreeSet<String>,
    notifications: BTreeSet<String>,
    maximum_frame_bytes: usize,
    servers_key: String,
    gesture_ticket_key: String,
    session_scoped: BTreeSet<String>,
    optionally_session_scoped: BTreeSet<String>,
    #[serde(default)]
    scoped_session_params: BTreeMap<String, BTreeSet<String>>,
    #[serde(default)]
    primary_session_params: BTreeMap<String, String>,
    #[serde(default)]
    optional_scoped_session_params: BTreeMap<String, BTreeSet<String>>,
    source_scoped: BTreeSet<String>,
    gesture_rules: BTreeMap<String, GestureRule>,
    // Required, as the lists above: a file without the click rule does not
    // parse, and a policy that did not parse denies every frame.
    click_only: BTreeSet<String>,
    click_window_ms: u64,
    non_trusting_levels: BTreeSet<String>,
    setting_methods: BTreeSet<String>,
    known_params: BTreeMap<String, KnownParams>,
    reply_shapes: BTreeMap<String, Value>,
    history_replies: BTreeSet<String>,
    path_keys: BTreeSet<String>,
    question_answers: QuestionAnswers,
    #[serde(default)]
    act_as_me_covers: BTreeSet<String>,
    #[serde(default)]
    act_as_me_managed_covers: BTreeSet<String>,
}

/// The rules.
#[derive(Debug)]
pub struct Policy {
    /// The origin acpmux accepts for the bundled pane (acpmux `server/local_app.rs`).
    pub pane_origin: String,
    /// The first frame of every connection, and only the first.
    pub initialize: String,
    /// Requests (`id` present) the page may send.
    pub requests: BTreeSet<String>,
    /// Notifications (no `id`).
    pub notifications: BTreeSet<String>,
    /// Longest frame the page may send.
    pub maximum_frame_bytes: usize,
    /// The key whose entries a harness spawns (C1).
    pub servers_key: String,
    /// Where a frame carries a gesture ticket (`params._meta.<key>`).
    pub gesture_ticket_key: String,
    /// Methods allowed only for a session the pane started or shows.
    pub session_scoped: BTreeSet<String>,
    /// Methods that may name a session (`sessionId`, the trust question's
    /// chat): a named one must be the pane's, none is fine
    /// (`optionallySessionScoped`).
    pub optionally_session_scoped: BTreeSet<String>,
    /// Params beside `sessionId` that name a session, which must be the pane's
    /// too (`_acpmux/side`'s `chat`).
    pub scoped_session_params: BTreeMap<String, BTreeSet<String>>,
    /// The primary session key for methods whose pane-scoped session reference is not named
    /// `sessionId` (model races use `parent`).
    pub primary_session_params: BTreeMap<String, String>,
    /// Params beside `sessionId` that may name a session: none is fine, a
    /// named one must be a string the pane holds (`_acpmux/offer_respond`'s
    /// `childSessionId`, which only an accepted offer names).
    pub optional_scoped_session_params: BTreeMap<String, BTreeSet<String>>,
    /// Methods that copy a session into a new one the pane controls.
    pub source_scoped: BTreeSet<String>,
    pub gesture_rules: BTreeMap<String, GestureRule>,
    /// The answer methods (the Swift host's `AcpmuxPaneMethods.answerAllowed`):
    /// when a frame of one needs a gesture, only a click grants it, never a
    /// gesture that typing left ([`crate::gesture::Gesture`]). The check
    /// refuses such a frame for any other gesture ([`crate::check::check_frame`]).
    pub click_only: BTreeSet<String>,
    /// How old the click may be, in milliseconds, when the host calls it a
    /// click (the Swift host's `AgentPaneUserGestures.answerWindow`). The
    /// host keeps the clock: this crate has none. 0 (a policy that did not
    /// parse): no click is fresh.
    pub click_window_ms: u64,
    /// Local `acp.trust.set` levels that do not trust (no gesture).
    pub non_trusting_levels: BTreeSet<String>,
    /// The methods that set a mode or an option (P1).
    pub setting_methods: BTreeSet<String>,
    pub known_params: BTreeMap<String, KnownParams>,
    pub reply_shapes: BTreeMap<String, ReplyShape>,
    /// The replies whose `result.events` hold the daemon's history.
    pub history_replies: BTreeSet<String>,
    /// The params a page frame may name a folder in, at any depth
    /// (`AcpmuxPathPolicy.keys`): such a frame waits for the host's path check.
    pub path_keys: BTreeSet<String>,
    pub question_answers: QuestionAnswers,
    /// The only frames input another process posts may grant while "Computer use can act as me"
    /// is on ([`crate::act_as_me`]): Send and Retry (`session/prompt`) and Approve
    /// (`_acpmux/queue_approve`). Empty (a policy that did not parse) covers nothing.
    pub act_as_me_covers: BTreeSet<String>,
    /// The frames posted input may grant only while an administrator's profile holds the grant
    /// ([`crate::act_as_me::Holder::Managed`]): saving a Cloud environment (`cloud.environment.update`,
    /// `cloud.environment.create`). The person's own grant never reaches them.
    pub act_as_me_managed_covers: BTreeSet<String>,
}

pub fn policy() -> &'static Policy {
    static POLICY: OnceLock<Policy> = OnceLock::new();
    POLICY.get_or_init(|| {
        // policy.json is built in; tests/parity.rs fails on a file that does
        // not parse. Should it not, the policy denies everything (no method,
        // every frame too large) instead of ending the host.
        let raw: Raw = serde_json::from_str(&policy_json()).unwrap_or_default();
        // A shape that does not parse filters everything out (an empty
        // result), never lets its replies through unfiltered.
        let reply_shapes = raw
            .reply_shapes
            .iter()
            .map(|(k, v)| {
                (k.clone(), ReplyShape::from_json(v).unwrap_or(ReplyShape::Object(BTreeMap::new())))
            })
            .collect();
        Policy {
            pane_origin: raw.pane_origin,
            initialize: raw.initialize,
            requests: raw.requests,
            notifications: raw.notifications,
            maximum_frame_bytes: raw.maximum_frame_bytes,
            servers_key: raw.servers_key,
            gesture_ticket_key: raw.gesture_ticket_key,
            session_scoped: raw.session_scoped,
            optionally_session_scoped: raw.optionally_session_scoped,
            scoped_session_params: raw.scoped_session_params,
            primary_session_params: raw.primary_session_params,
            optional_scoped_session_params: raw.optional_scoped_session_params,
            source_scoped: raw.source_scoped,
            gesture_rules: raw.gesture_rules,
            click_only: raw.click_only,
            click_window_ms: raw.click_window_ms,
            non_trusting_levels: raw.non_trusting_levels,
            setting_methods: raw.setting_methods,
            known_params: raw.known_params,
            reply_shapes,
            history_replies: raw.history_replies,
            path_keys: raw.path_keys,
            question_answers: raw.question_answers,
            act_as_me_covers: raw.act_as_me_covers,
            act_as_me_managed_covers: raw.act_as_me_managed_covers,
        }
    })
}
