//! `cmux device add HOST --yes --hub`'s second half: this Mac joined to the same hub as the same
//! person (cmuxterm-hq docs/design/remote-spin-up.md, section 2.1: "A Door A join writes the
//! same-person grant for the Mac that ran it"). The far machine's join grants the person's own
//! machines; this Mac counts as one only with a join of its own, as that person.
//!
//! What signing in to the app did with the old agent daemon (`acpmux machine enroll-self`), done
//! here with no daemon: a join token minted with the person's access token, redeemed in this
//! Mac's node home as a sign-in's join (`cmux_share_host::join`, `joined_by: sign-in`, recorded
//! under that person). A Mac already joined as this person to this hub changes nothing; one
//! joined as another person or to another hub is left alone and said so, with its next step.
//! `cmux share-host serve` picks the new join up by itself (it watches the credential file).

use std::time::Instant;

use cmux_json::JsonSet as _;
use serde_json::Value;
use zeroize::Zeroizing;

use super::ssh_join::Hub as _;

/// What the add did for this Mac.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum ThisMac {
    /// Already joined as this person to this hub: nothing changed.
    Ready,
    /// Joined now.
    Joined,
    /// Not joined as this person: what is in the way and the next step.
    Blocked { message: String, next: String },
}

impl ThisMac {
    pub(crate) fn as_str(&self) -> &'static str {
        match self {
            Self::Ready => "ready",
            Self::Joined => "joined",
            Self::Blocked { .. } => "blocked",
        }
    }
}

/// The this-mac step's result.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Done {
    pub state: ThisMac,
    pub join_ms: u64,
}

impl Done {
    /// The `--json` answer's `thisMac`.
    pub(crate) fn to_value(&self) -> Value {
        let mut mac = serde_json::json!({"state": self.state.as_str(), "joinMs": self.join_ms});
        if let ThisMac::Blocked { message, next } = &self.state {
            mac.set("message", Value::from(message.as_str()));
            mac.set("next", Value::from(next.as_str()));
        }
        mac
    }
}

fn blocked(message: &str, next: &str) -> ThisMac {
    ThisMac::Blocked { message: message.to_owned(), next: next.to_owned() }
}

/// The person a cmux access token acts for: its `sub` claim, unverified (the hub checks the token
/// itself), as a safe id. None for a token that is no JWT or names no one.
fn access_token_user(token: &str) -> Option<String> {
    use base64::Engine as _;
    let payload = token.trim().split('.').nth(1)?;
    let bytes = base64::engine::general_purpose::URL_SAFE_NO_PAD
        .decode(payload.trim_end_matches('='))
        .ok()?;
    let claims: Value = serde_json::from_slice(&bytes).ok()?;
    let user = claims.get("sub")?.as_str()?;
    let safe = !user.is_empty()
        && user.len() <= 256
        && !user.contains("cmj_")
        && !user.contains("cmm_")
        && !user.chars().any(char::is_control);
    safe.then(|| user.to_owned())
}

/// Makes sure this Mac is joined to `hub` as the person whose access token is `access`, timed.
pub(crate) async fn run(hub: &str, access: &str) -> Done {
    let began = Instant::now();
    let state = ensure(hub, access).await;
    Done { state, join_ms: u64::try_from(began.elapsed().as_millis()).unwrap_or(u64::MAX) }
}

async fn ensure(hub: &str, access: &str) -> ThisMac {
    let Some(user) = access_token_user(access) else {
        return blocked(
            "this sign-in names no person, so this Mac was not joined to the cmux hub",
            "sign in to cmux on this Mac (`cmux login`), then add the machine again",
        );
    };
    let Some(home) = crate::node_home::path() else {
        return blocked(
            "this cmux belongs to no app, so this Mac has no home to join in",
            "add the machine from the cmux app's own CLI, or set ACPMUX_HOME",
        );
    };
    if let Some(joined) = cmux_share_host::join::joined_here(&home) {
        let same_hub = cmux_share_host::join::hub_origin(Some(joined.hub_origin.clone()))
            .is_ok_and(|origin| origin == hub);
        if !same_hub {
            return blocked(
                &format!("this Mac is joined to another cmux hub than {hub}"),
                "add the machine through that hub (--platform), then add it again",
            );
        }
        if joined.user_id.as_deref().is_some_and(|joined_as| joined_as != user) {
            return blocked(
                "this Mac is joined to cmux as another person, so it is not one of your machines there",
                "sign in to cmux on this Mac as the person adding machines, then add it again",
            );
        }
        return ThisMac::Ready;
    }
    let person = match super::ssh_join::PersonHub::new(Some(hub.to_owned()), access) {
        Ok(person) => person,
        Err(error) => {
            return blocked(
                &format!("the cmux hub origin is not usable ({error:#})"),
                "pass an https hub origin (--platform), then add the machine again",
            );
        }
    };
    let minted = match person.mint(Some("this Mac")).await {
        Ok(minted) => minted,
        Err(error) => {
            let failure = super::ssh_join::hub_failure(hub, &error);
            return blocked(
                &format!("this Mac did not get a join line ({})", failure.message),
                &failure.next,
            );
        }
    };
    let request = cmux_share_host::join::JoinRequest {
        hub: Some(hub.to_owned()),
        name: None,
        replace: false,
        token: Some(Zeroizing::new(minted.token.as_str().to_owned())),
        sign_in: Some(cmux_share_host::join::SignIn { owner: user }),
    };
    drop(minted);
    match cmux_share_host::join::join(&home, request).await {
        Ok(joined) if joined.joined => ThisMac::Joined,
        Ok(_) => ThisMac::Ready,
        Err(error) => blocked(
            &format!("this Mac did not join the cmux hub ({})", error.message),
            "run `cmux host join --status` to see this Mac's join, then add the machine again",
        ),
    }
}

/// The add's last line: the machine, the whole command's `seconds`, and this Mac's state.
pub(crate) fn added_line(name: &str, seconds: u64, this_mac: Option<&Done>) -> String {
    match this_mac {
        Some(Done { state: ThisMac::Blocked { message, next }, .. }) => format!(
            "Added {name} in {seconds} s, but this Mac is not one of your machines there yet: {message}\nnext: {next}"
        ),
        _ => format!("Added {name} in {seconds} s."),
    }
}
