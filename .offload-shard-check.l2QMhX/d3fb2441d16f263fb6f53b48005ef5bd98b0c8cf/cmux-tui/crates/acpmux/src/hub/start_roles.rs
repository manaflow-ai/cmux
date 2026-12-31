//! `_meta.acpmux.roles` on session/new: the role addresses (`goal:|area:|topic:NAME`, `mesh.rs`
//! `valid_role`) a new session claims as it starts, so a sender can reach it by one address
//! from the first moment (`cmux chat --topic T`), on any route that creates it here: a chat
//! placed on this daemon, on a peer (its session/new carries the same meta) or on a Cloud
//! machine. Each is checked before the session is made, so a bad address starts nothing; each
//! is claimed as `acpmux role claim` would (`successors.rs` `claim_role`: the latest claim
//! wins), right after the create.

use super::*;

/// The `_meta.acpmux` field.
pub(crate) const FIELD: &str = "roles";

fn refused(why: &str) -> RpcError {
    RpcError::invalid_params(format!("{FIELD}: {why}")).with_data(json!({"reason": "role.invalid"}))
}

/// The role addresses `meta` (the request's `_meta.acpmux`) asks for, trimmed and without
/// repeats. Absent or null: none. Not a list of text, more than `MAX_ROLES`, or an address that
/// is no role: refused.
fn requested(meta: Option<&Value>) -> Result<Vec<String>, RpcError> {
    let Some(value) = meta.and_then(|m| m.get(FIELD)).filter(|v| !v.is_null()) else {
        return Ok(Vec::new());
    };
    let list = value.as_array().ok_or_else(|| refused("must be a list of role addresses"))?;
    if list.len() > crate::mesh::MAX_ROLES {
        return Err(refused(&format!("at most {} addresses", crate::mesh::MAX_ROLES)));
    }
    let mut out: Vec<String> = Vec::with_capacity(list.len());
    for item in list {
        let address = item.as_str().ok_or_else(|| refused("each address must be text"))?.trim();
        if !crate::mesh::valid_role(address) {
            return Err(refused(&format!(
                "{address:?} is no role address: give goal:SLUG, area:NAME or topic:NAME \
                 (letters, digits, '.', '_', '-', up to 128)"
            )));
        }
        if !out.iter().any(|a| a == address) {
            out.push(address.to_owned());
        }
    }
    Ok(out)
}

impl Hub {
    /// [`requested`]: session/new's `_meta.acpmux.roles`, checked before the session is made.
    pub(crate) fn start_roles(meta: Option<&Value>) -> Result<Vec<String>, RpcError> {
        requested(meta)
    }

    /// session/new's `_meta.acpmux.tags` and `roles` on the session just made.
    pub(crate) fn start_tags_and_roles(
        &self,
        session: &Arc<Session>,
        meta: Option<&Value>,
        roles: &[String],
    ) {
        if let Some(tags) = meta.and_then(|m| m.get("tags")).and_then(Value::as_object)
            && !tags.is_empty()
        {
            self.set_tags(session, Some(tags), &[], None);
        }
        self.claim_start_roles(session, roles);
    }

    /// Claims `roles` (already checked by `requested`) for the session just made. A claim
    /// cannot fail for a checked address; one that does is logged and the rest still go.
    pub(crate) fn claim_start_roles(&self, session: &Arc<Session>, roles: &[String]) {
        for address in roles {
            if let Err(error) = self.claim_role(session, address) {
                tracing::warn!(session = %session.id, %address, ?error, "start role claim failed");
            }
        }
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "start_roles_tests.rs"]
mod tests;
