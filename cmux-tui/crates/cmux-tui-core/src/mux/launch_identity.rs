//! The session host's side of launch credentials (plans/cmux-next/identity.md
//! sections 2 and 3): it mints one per terminal child and per ACP session,
//! and turns a presented credential into the request's actor.

use std::time::{SystemTime, UNIX_EPOCH};

use serde_json::{Value, json};

use super::*;
use crate::launch_credential::{
    Claims, HelperAccess, HelperGrant, VerifyError, clean_helper_name, valid_subject,
};

/// What a presented credential means.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum CredentialCheck {
    /// It verified and names a live subject of this session.
    Verified(Actor),
    /// Its key was dropped by rotation: the request counts as if it carried
    /// no credential.
    UnknownKey,
    /// Tampered, malformed, for another session or for a closed terminal.
    /// The reason is a stable wire word.
    Refused(&'static str),
}

impl Mux {
    /// The credential a new terminal's child receives; None when minting
    /// fails (the child then has none and its calls are the user's).
    pub(crate) fn mint_terminal_credential(&self, terminal: &TerminalPublicId) -> Option<String> {
        let credential =
            self.launch_identity.mint(&self.claims(Some(terminal.as_str()), None, None, None))?;
        self.launch_identity.note_pending_terminal(terminal.as_str());
        Some(credential)
    }

    /// `credential.mint {acp_session, agent?}`: a credential for one acpmux
    /// ACP session. acpmux owns that session's lifetime: the daemon cannot
    /// see it, so such a credential stays valid until two rotations drop
    /// its key (slice 4 adds acpmux-side revocation).
    pub(crate) fn mint_acp_session_credential(
        &self,
        acp_session: &str,
        agent: Option<&str>,
    ) -> Result<Value, ResourceError> {
        if !valid_subject(acp_session) {
            return Err(ResourceError::validation_invalid(Some("acp_session"), "invalid_subject"));
        }
        if agent.is_some_and(|agent| !valid_subject(agent)) {
            return Err(ResourceError::validation_invalid(Some("agent"), "invalid_subject"));
        }
        let claims = self.claims(None, Some(acp_session), agent, None);
        let actor =
            Actor::AcpSession { id: acp_session.to_string(), agent: agent.map(str::to_string) };
        match self.launch_identity.mint(&claims) {
            Some(credential) => Ok(json!({"credential": credential, "actor": actor.wire()})),
            None => Err(ResourceError::operation_failed(
                "credential.mint",
                "no launch key is available",
                json!({"reason": "no_launch_key"}),
            )),
        }
    }

    /// `credential.mint {helper, access, name?, pid?}`: sets what the helper app
    /// `key` may ask for and returns the credential that names it. `access`
    /// None removes the helper's entry (no credential is returned; one it
    /// already holds gets nothing from the next request on). The connection
    /// gate already checked that the verified cmux app asks.
    pub(crate) fn grant_helper(
        &self,
        key: &str,
        access: Option<HelperAccess>,
        name: Option<&str>,
        pid: Option<u32>,
    ) -> Result<Value, ResourceError> {
        if !valid_subject(key) {
            return Err(ResourceError::validation_invalid(Some("helper"), "invalid_subject"));
        }
        // The helper's process first, also when its access is removed: from
        // then on that process and what it starts are the helper's, with or
        // without a credential.
        if let Some(pid) = pid {
            let reads_starts = cfg!(any(target_os = "linux", target_os = "macos"));
            let named = self.launch_identity.helper_connections.set_process(
                key,
                pid,
                crate::process_resources::process_start,
                reads_starts,
            );
            if !named {
                return Err(ResourceError::validation_invalid(Some("pid"), "no_such_process"));
            }
        }
        let failed = |message: &str, reason: &str| {
            ResourceError::operation_failed("credential.mint", message, json!({"reason": reason}))
        };
        let Some(access) = access else {
            self.launch_identity.helper_grants.set(key, None).map_err(|_| {
                failed(
                    "the helper has no access for this run, but the removal was not saved",
                    "helper_grants_not_saved",
                )
            })?;
            return Ok(json!({"credential": null, "helper": key, "access": "none"}));
        };
        // Minted before the entry is stored: a failed mint leaves no entry
        // that nobody holds a credential for.
        let credential = self
            .launch_identity
            .mint(&self.claims(None, None, None, Some(key)))
            .ok_or_else(|| failed("no launch key is available", "no_launch_key"))?;
        let grant = HelperGrant { access, name: name.and_then(clean_helper_name) };
        self.launch_identity
            .helper_grants
            .set(key, Some(grant))
            .map_err(|_| failed("the helper's access was not saved", "helper_grants_not_saved"))?;
        let actor = Actor::Helper { id: key.to_string() };
        Ok(json!({
            "credential": credential,
            "helper": key,
            "access": access.wire(),
            "actor": actor.wire(),
        }))
    }

    /// What the helper app `key` may ask for now; None is no access.
    pub(crate) fn helper_grant(&self, key: &str) -> Option<HelperGrant> {
        self.launch_identity.helper_grants.get(key)
    }

    /// `helper-bind`: the connection `client` is the helper app's that
    /// `credential` names, for its life. The helper's key, or why not (a
    /// stable word).
    pub(crate) fn bind_helper_connection(
        &self,
        client: u64,
        credential: &str,
    ) -> Result<String, &'static str> {
        match self.check_launch_credential(credential) {
            CredentialCheck::Verified(Actor::Helper { id }) => {
                if self.launch_identity.helper_connections.bind(client, &id) {
                    Ok(id)
                } else {
                    Err("credential_not_this_helper")
                }
            }
            CredentialCheck::Verified(_) => Err("credential_not_a_helper"),
            CredentialCheck::UnknownKey => Err("unknown_key"),
            CredentialCheck::Refused(reason) => Err(reason),
        }
    }

    /// At accept: the connection `client` of the process `pid` is a helper
    /// app's when that process is the helper's or one it started.
    pub(crate) fn bind_helper_process_connection(&self, client: u64, pid: u32) {
        let connections = &self.launch_identity.helper_connections;
        let helper = connections.helper_of_process(
            pid,
            crate::process_resources::parent_process,
            crate::process_resources::process_start,
        );
        if let Some(key) = helper {
            connections.bind(client, &key);
            self.report_internal_note(format!(
                "helper {key}: its process opened connection {client}"
            ));
        }
    }

    /// The helper app the connection `client` is bound to.
    pub(crate) fn helper_connection(&self, client: u64) -> Option<String> {
        self.launch_identity.helper_connections.get(client)
    }

    /// The connection `client` is gone.
    pub(crate) fn forget_helper_connection(&self, client: u64) {
        self.launch_identity.helper_connections.forget(client);
    }

    fn claims(
        &self,
        terminal: Option<&str>,
        acp_session: Option<&str>,
        agent: Option<&str>,
        helper: Option<&str>,
    ) -> Claims {
        Claims {
            v: 1,
            host: self.session_public_id.as_str().to_string(),
            terminal: terminal.map(str::to_string),
            acp_session: acp_session.map(str::to_string),
            agent: agent.map(str::to_string),
            helper: helper.map(str::to_string),
            iat: SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |since| since.as_secs()),
        }
    }

    /// Check a credential. Liveness reads mux state only, never the
    /// registry, so callers run it before `commit_state` takes its locks.
    pub(crate) fn check_launch_credential(&self, credential: &str) -> CredentialCheck {
        let claims = match self.launch_identity.verify(credential) {
            Ok(claims) => claims,
            Err(VerifyError::UnknownKey) => return CredentialCheck::UnknownKey,
            Err(VerifyError::Malformed) => return CredentialCheck::Refused("credential_malformed"),
            Err(VerifyError::BadMac) => return CredentialCheck::Refused("credential_invalid"),
        };
        if claims.host != self.session_public_id.as_str() {
            return CredentialCheck::Refused("credential_foreign_host");
        }
        match (claims.terminal, claims.acp_session, claims.helper) {
            // A poisoned session state cannot show the terminal is still open (a panicked change may have half
            // removed it): fail closed, as the other auth checks do on a poisoned lock.
            (Some(_), None, None) if self.state.is_poisoned() => {
                CredentialCheck::Refused("credential_closed")
            }
            (Some(terminal), None, None) => {
                // A terminal minted for but not committed yet (its child may
                // call cmux before the creation commits) counts as live.
                let committed = TerminalPublicId::parse(terminal.clone())
                    .is_ok_and(|terminal| self.terminal_resource_surface(&terminal).is_some());
                let live = self.launch_identity.terminal_live(&terminal, committed);
                if live {
                    CredentialCheck::Verified(Actor::Terminal { id: terminal })
                } else {
                    CredentialCheck::Refused("credential_closed")
                }
            }
            (None, Some(id), None) => {
                CredentialCheck::Verified(Actor::AcpSession { id, agent: claims.agent })
            }
            // A helper's credential says who asks; what it may ask for is
            // its grant's, read at each request (server/origin_gate/helper_control.rs).
            (None, None, Some(id)) => CredentialCheck::Verified(Actor::Helper { id }),
            _ => CredentialCheck::Refused("credential_malformed"),
        }
    }

    /// `credential.verify`: never an error for a bad credential, an answer.
    pub(crate) fn verify_launch_credential(&self, credential: &str) -> Value {
        match self.check_launch_credential(credential) {
            CredentialCheck::Verified(actor) => json!({"valid": true, "actor": actor.wire()}),
            CredentialCheck::UnknownKey => json!({"valid": false, "reason": "unknown_key"}),
            CredentialCheck::Refused(reason) => json!({"valid": false, "reason": reason}),
        }
    }

    /// The actor of one request: `connection` is what the connection proves,
    /// `credential` what the request presents. A verified credential wins
    /// over the connection's own identity; a dropped key counts as absent; a
    /// refused credential refuses the request (`validation.invalid` on field
    /// `credential`). Only a local connection may present one.
    pub(crate) fn request_actor(
        &self,
        connection: Actor,
        credential: Option<&str>,
    ) -> Result<Actor, ResourceError> {
        let Some(credential) = credential else { return Ok(connection) };
        let refuse =
            |reason: &'static str| ResourceError::validation_invalid(Some("credential"), reason);
        if !matches!(
            connection,
            Actor::User { .. }
                | Actor::Frontend { .. }
                | Actor::Terminal { .. }
                | Actor::Helper { .. }
        ) {
            return Err(refuse("credential_not_local"));
        }
        match self.check_launch_credential(credential) {
            // A connection that is a helper's stays that helper's: no other
            // credential makes its request anyone else's.
            CredentialCheck::Verified(actor)
                if matches!(connection, Actor::Helper { .. }) && actor != connection =>
            {
                Err(refuse("credential_not_this_helper"))
            }
            CredentialCheck::Verified(actor) => Ok(actor),
            CredentialCheck::UnknownKey => Ok(connection),
            CredentialCheck::Refused(reason) => Err(refuse(reason)),
        }
    }

    /// `credential.rotate`; the connection gate already checked the owner.
    pub(crate) fn rotate_launch_keys(&self, idempotency_key: &str) -> Result<Value, ResourceError> {
        let (kid, replayed) = self.launch_identity.rotate(idempotency_key).map_err(|error| {
            ResourceError::operation_failed(
                "credential.rotate",
                "the launch keys could not be rotated",
                json!({"reason": "rotate_failed", "error": error.to_string()}),
            )
        })?;
        let (_, generation) = self.registry_identity();
        // The keys are the session host's, not the registry's: revision 0.
        Ok(
            json!({"value": {"kid": kid}, "generation": generation, "revision": "0", "replayed": replayed}),
        )
    }
}
