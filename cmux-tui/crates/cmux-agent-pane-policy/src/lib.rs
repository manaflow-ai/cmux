//! What a cmux host lets the agent pane page send to acpmux, and how the host
//! reaches acpmux (design B, plans/cmux-next/localapp-isolation-spike.md): the
//! host owns the WebSocket, puts the LocalApp token in the first frame, checks
//! every page frame and relays it; the page never sees an endpoint or a token.
//!
//! The rules are cmux-next's Swift host's (CmuxNextAgentPane), in one place a
//! Rust host (the GPUI app) and later the Swift app read: the lists are data
//! (`policy.json`), the checks are functions with no host state. A host runs
//! one function on every page frame, [`check::check_frame`] (Swift
//! `AgentPaneTransport.checkOne`, in its order), and relays only the object
//! it returns ([`check::encode`]). The shared case files in `tests/cases` run
//! against this crate (`tests/parity.rs`); `tests/swift.rs` checks the
//! tables and the click rule against the Swift host's (for example
//! `AcpmuxPaneMethods.requests`, `knownParams`, `answerAllowed`), and
//! `tests/typescript.rs`
//! against what the page sends (webviews/src/agent-session/acpmux).
//!
//! Host-owned (state or disk; the Rust host that adopts this crate implements
//! them, owner: the GPUI lane, cmux2-gpui `apps/cmux2` agent pane host, with
//! the acpmux owner's review; Swift counterparts in CmuxNextAgentPane):
//! - the folder check against the pane's roots, which reads the disk
//!   (`AcpmuxPathPolicy.check`, `canonical`); this crate only says which
//!   frames wait for it ([`check::needs_path_check`], `policy.json` `path_keys`);
//!   a session/new for another machine (a non-empty `_meta.acpmux.peer`) names
//!   that machine's folder, so its `cwd` gets only a shape check (absolute, no
//!   NUL, at most 4096 bytes) and goes as named (`AcpmuxPathPolicy+Peer`);
//! - in that folder step, a session/new's `_meta.acpmux.noProject` (Do not
//!   work in a project): the host strips it, since it is the pane's own and
//!   never reaches acpmux, and fills a missing cwd with the agent-home folder
//!   instead of the pane's root (`AcpmuxPathPolicy` product rule 1);
//! - feeding the pane's scope: [`sessions::PaneSessions`] ports
//!   `AcpmuxPaneSessions` (`add`, `sent`, `observe`, `holdsSource`), the host
//!   calls it with what the pane sent and the daemon answered, and decides the
//!   click's scope credit; the session folders (`observeFolder`) stay here;
//! - feeding [`gesture::PermissionOptions`] every daemon frame (`observe`):
//!   it tells a deny from an allow and a question from a tool permission (only
//!   a question's `_acpmux/permission_respond` may carry `answers`, checked by
//!   [`answers::breaks_answers_rule`] against `policy.json` `question_answers`,
//!   the same rule as the Swift host's);
//! - the person's gesture: the host records it from its own input events,
//!   times it (`policy.json` `click_window_ms`) and tells the check which
//!   one it holds ([`Gesture`]: none, a key, a click). The check refuses an
//!   answer method (`policy.json` `click_only`) that needs a gesture unless
//!   the host holds a click; the host spends that click and its gesture
//!   grant on a frame whose facts say `needs_click`, so one click answers
//!   one time ([`check::Facts::needs_click`]; `AgentPaneUserGestures
//!   .hasFreshAnswerGesture`, `consumeAnswerClick`);
//! - gesture tickets, records and the mode confirmation sheet
//!   (`AgentPaneUserGestures`, `AgentPaneModeConfirmation`), and the folder
//!   harness sheet (`confirmHarnessEnable`: the user's Enable, the confirmed
//!   `sha256` the host adds; `Facts::harness_enable` says when);
//! - request ids: the relay id map, the in-flight refusal and the reply id
//!   rewrite (`AcpmuxRequestIds`); this crate gives the reply filter
//!   ([`reply`]) and the encoding with a relay id ([`check::encode`]);
//! - the socket: closing with 1008 on a first frame that is not `initialize`
//!   ([`check::closes_connection`] says when), the outbound limits.
//!
//! Review: the protocol/origin lead (ad349) and the acpmux owner. A change to
//! `policy.json` needs that review.

pub mod build_identity;

#[cfg(feature = "policy")]
pub mod act_as_me;
#[cfg(feature = "policy")]
pub mod agent_pane_tunables;
#[cfg(feature = "policy")]
pub mod answers;
#[cfg(feature = "policy")]
pub mod canonical;
#[cfg(feature = "policy")]
pub mod check;
#[cfg(feature = "policy")]
pub mod connection;
#[cfg(feature = "policy")]
pub mod data;
#[cfg(feature = "policy")]
pub mod environment;
#[cfg(feature = "policy")]
pub mod error;
#[cfg(feature = "policy")]
pub mod ffi;
#[cfg(feature = "policy")]
pub mod frame;
#[cfg(feature = "policy")]
pub mod gesture;
#[cfg(feature = "policy")]
pub mod handshake_reply;
#[cfg(feature = "policy")]
pub mod home_rule;
#[cfg(feature = "policy")]
pub mod json_keys;
#[cfg(feature = "policy")]
mod new_tab_project_groups;
#[cfg(feature = "policy")]
pub mod new_tab_projects;
#[cfg(feature = "policy")]
pub mod page_request;
#[cfg(feature = "policy")]
pub mod params;
#[cfg(feature = "policy")]
pub mod path_policy;
#[cfg(feature = "policy")]
pub mod prompt;
#[cfg(feature = "policy")]
pub mod pull_request;
#[cfg(feature = "policy")]
pub mod reply;
#[cfg(feature = "policy")]
pub mod service_wait;
#[cfg(feature = "policy")]
pub mod session_routing;
#[cfg(feature = "policy")]
pub mod sessions;
#[cfg(feature = "policy")]
pub mod share_roles;

#[cfg(feature = "policy")]
pub use check::{Checked, Facts, FrameState, PaneScope, check_frame};
#[cfg(feature = "policy")]
pub use data::{GestureRule, Policy, ReplyShape, policy};
#[cfg(feature = "policy")]
pub use error::Refusal;
#[cfg(feature = "policy")]
pub use frame::{
    Decision, RefusalNote, Refused, allowlist_check, allowlist_decision, refusal_frame,
    refusal_frame_noted,
};
#[cfg(feature = "policy")]
pub use gesture::Gesture;
#[cfg(feature = "policy")]
pub use sessions::PaneSessions;

#[cfg(test)]
mod feature_gate_tests {
    #[test]
    fn policy_deps_are_gated_behind_optional_feature() {
        let manifest = include_str!("../Cargo.toml");
        let deps =
            manifest.split_once("[dependencies]").expect("Cargo.toml missing [dependencies]").1;
        for dep in [
            "cmux-unix-socket",
            "regex",
            "serde",
            "serde_json",
            "sha2",
            "unicode-normalization",
            "unicode-segmentation",
        ] {
            let needle = format!("\"dep:{dep}\"");
            assert!(manifest.contains(&needle), "Cargo.toml must gate {dep} via {needle}");
            let dep_line = deps
                .lines()
                .find(|line| line.trim().starts_with(&format!("{dep} =")))
                .unwrap_or_else(|| panic!("Cargo.toml missing {dep}"));
            assert!(
                dep_line.contains("optional = true"),
                "Cargo.toml {dep} must be optional = true so build_identity callers skip it: {dep_line}"
            );
        }
    }
}
