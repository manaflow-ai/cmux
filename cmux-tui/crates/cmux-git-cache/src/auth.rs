//! Which callers upstream confirmed can read which repository, for a short time.
//!
//! The key is the SHA-256 of the caller's `Authorization` value ("anon" without one), the
//! tenant and the repository. Only upstream's 200 grants; any refusal revokes. The token
//! itself is never kept.

use sha2::{Digest, Sha256};
use std::borrow::Borrow;
use std::collections::HashMap;
use std::hash::{Hash, Hasher};
use std::sync::Mutex;
use std::time::{Duration, Instant};

/// The caller's key: a hash, safe to log (its first 12 characters are what logs show).
pub fn caller_key(authorization: Option<&[u8]>) -> String {
    match authorization {
        None => "anon".to_owned(),
        Some(value) => hex::encode(Sha256::digest(value)),
    }
}

/// The part of a caller key a log line may show.
pub fn short(key: &str) -> &str {
    key.get(..key.floor_char_boundary(key.len().min(12))).unwrap_or_default()
}

#[derive(Eq)]
struct AuthKey {
    caller: String,
    tenant: String,
    repo: String,
}

trait AuthKeyRef {
    fn parts(&self) -> (&str, &str, &str);
}

impl AuthKeyRef for AuthKey {
    #[inline]
    fn parts(&self) -> (&str, &str, &str) {
        (&self.caller, &self.tenant, &self.repo)
    }
}

impl AuthKeyRef for (&str, &str, &str) {
    #[inline]
    fn parts(&self) -> (&str, &str, &str) {
        *self
    }
}

impl<'a> Borrow<dyn AuthKeyRef + 'a> for AuthKey {
    #[inline]
    fn borrow(&self) -> &(dyn AuthKeyRef + 'a) {
        self
    }
}

impl PartialEq for AuthKey {
    #[inline]
    fn eq(&self, other: &Self) -> bool {
        self.parts() == other.parts()
    }
}

impl Hash for AuthKey {
    #[inline]
    fn hash<H: Hasher>(&self, state: &mut H) {
        self.parts().hash(state);
    }
}

impl PartialEq for dyn AuthKeyRef + '_ {
    #[inline]
    fn eq(&self, other: &Self) -> bool {
        self.parts() == other.parts()
    }
}

impl Eq for dyn AuthKeyRef + '_ {}

impl Hash for dyn AuthKeyRef + '_ {
    #[inline]
    fn hash<H: Hasher>(&self, state: &mut H) {
        self.parts().hash(state);
    }
}

pub struct AuthCache {
    ttl: Duration,
    map: Mutex<HashMap<AuthKey, Instant>>,
}

impl AuthCache {
    pub fn new(ttl: Duration) -> Self {
        Self { ttl, map: Mutex::new(HashMap::new()) }
    }

    pub fn allowed(&self, caller: &str, tenant: &str, repo: &str) -> bool {
        let mut map = self.map.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let lookup = (caller, tenant, repo);
        let lookup_ref: &dyn AuthKeyRef = &lookup;
        match map.get(lookup_ref) {
            Some(until) if *until > Instant::now() => true,
            Some(_) => {
                map.remove(lookup_ref);
                false
            }
            None => false,
        }
    }

    pub fn grant(&self, caller: &str, tenant: &str, repo: &str) {
        let mut map = self.map.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let now = Instant::now();
        let lookup = (caller, tenant, repo);
        let lookup_ref: &dyn AuthKeyRef = &lookup;
        if let Some(until) = map.get_mut(lookup_ref) {
            *until = now.checked_add(self.ttl).unwrap_or(now);
            return;
        }
        if map.len() > 4096 {
            map.retain(|_, until| *until > now);
        }
        map.insert(
            AuthKey { caller: caller.to_owned(), tenant: tenant.to_owned(), repo: repo.to_owned() },
            now.checked_add(self.ttl).unwrap_or(now),
        );
    }

    pub fn revoke(&self, caller: &str, tenant: &str, repo: &str) {
        let mut map = self.map.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let lookup = (caller, tenant, repo);
        let lookup_ref: &dyn AuthKeyRef = &lookup;
        map.remove(lookup_ref);
    }
}

#[cfg(test)]
#[path = "auth_tests.rs"]
mod tests;
