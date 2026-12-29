//! Owner sockets of other daemon services on the same lease (the feed
//! client's `/v1/wire/feed`, plans/cmux-next/feed-page.md): the service
//! opens the socket through this link's backend with the lease's bearer, so
//! the token never leaves this crate, and waits for a new lease the same
//! way this link's own drivers do (cancellable, no sleep).

use std::time::{Duration, Instant};

use super::{CloudConversations, CloudEvent, CloudWire, ConnectError};

/// One open owner socket and the lease generation it was opened with.
pub struct OwnerWire {
    pub wire: Box<dyn CloudWire>,
    /// Compare with [`CloudConversations::lease_generation`]: a new lease
    /// means the socket reconnects with the new token.
    pub generation: u64,
    /// The cloud user id (JWT `sub`) of the lease, unverified.
    pub account: Option<String>,
}

/// The lease's bearer for a socket the holder opens itself (the machine state sockets, which go to
/// the platform origin the app names, not the lease's API origin). The token is zeroized on drop.
pub struct LeaseBearer {
    pub token: zeroize::Zeroizing<String>,
    /// The lease generation the token belongs to ([`CloudConversations::lease_generation`]).
    pub generation: u64,
}

/// Why an owner socket did not open.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum OwnerWireError {
    /// No lease: wait for a sign-in.
    SignedOut,
    /// The lease expired: wait for a new one (announced to the app).
    Expired,
    /// The upgrade was answered 401: this token is refused, wait for another.
    Unauthenticated,
    /// 403, 404 or 410: the owner refuses this principal.
    Forbidden,
    /// The network or the owner is down: retry after a backoff.
    Unavailable(String),
}

impl CloudConversations {
    /// Opens `path` (`/v1/wire/feed`) on the lease's origin with its bearer.
    /// The error carries the lease generation it saw, for
    /// [`Self::wait_lease_change`].
    pub fn open_owner_wire(&self, path: &str) -> Result<OwnerWire, (OwnerWireError, u64)> {
        let generation = self.inner.generation();
        let session = match self.inner.stream_session() {
            Ok(session) => session,
            Err("signed_out") => return Err((OwnerWireError::SignedOut, generation)),
            Err(_) => return Err((OwnerWireError::Expired, generation)),
        };
        let url = session.ws_url(path);
        match self.inner.backend.connect(&url, session.bearer(), session.client_version.as_deref())
        {
            Ok(wire) => Ok(OwnerWire {
                wire,
                generation: session.generation,
                account: session.account.clone(),
            }),
            Err(ConnectError::Unauthenticated) => {
                Err((OwnerWireError::Unauthenticated, session.generation))
            }
            Err(ConnectError::Forbidden) => Err((OwnerWireError::Forbidden, session.generation)),
            Err(ConnectError::Unavailable(reason)) => {
                Err((OwnerWireError::Unavailable(reason), session.generation))
            }
        }
    }

    /// The person's current bearer, read like [`Self::open_owner_wire`] reads it (an expiring or
    /// expired lease announces `cloud-session-needed` to the app). A tailscale lease has no bearer
    /// (`Forbidden`). The error carries the lease generation it saw.
    pub fn lease_bearer(&self) -> Result<LeaseBearer, (OwnerWireError, u64)> {
        let generation = self.inner.generation();
        let session = match self.inner.stream_session() {
            Ok(session) => session,
            Err("signed_out") => return Err((OwnerWireError::SignedOut, generation)),
            Err(_) => return Err((OwnerWireError::Expired, generation)),
        };
        match session.bearer() {
            Some(token) if session.agent.is_none() => Ok(LeaseBearer {
                token: zeroize::Zeroizing::new(token.to_owned()),
                generation: session.generation,
            }),
            _ => Err((OwnerWireError::Forbidden, session.generation)),
        }
    }

    /// The current lease generation (it moves on every set and clear).
    pub fn lease_generation(&self) -> u64 {
        self.inner.generation()
    }

    /// Waits up to `timeout` for the lease generation to move past
    /// `generation`, for a shutdown, or for [`Self::wake_lease_waiters`].
    pub fn wait_lease_change(&self, generation: u64, timeout: Duration) {
        let now = Instant::now();
        let deadline = now.checked_add(timeout).unwrap_or(now);
        loop {
            let seen = self.inner.signal_now();
            if self.inner.generation() != generation
                || self.inner.shutdown.load(std::sync::atomic::Ordering::SeqCst)
            {
                return;
            }
            let left = deadline.saturating_duration_since(Instant::now());
            if left.is_zero() {
                return;
            }
            self.inner.wait(seen, left);
            // Any signal ends the wait (a waker asked for it, or the lease moved).
            if self.inner.signal_now() != seen {
                return;
            }
        }
    }

    /// Ends every [`Self::wait_lease_change`] now (its caller stops).
    pub fn wake_lease_waiters(&self) {
        self.inner.notify();
    }

    /// An owner socket's upgrade was refused (401) on lease `generation`:
    /// the app hears `cloud-session-needed {reason: "unauthenticated"}` and
    /// renews the lease, as for this link's own sockets.
    pub fn report_unauthenticated(&self, generation: u64) {
        let expires_at = {
            let lease = self.inner.lease.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            match &lease.session {
                Some(session) if lease.generation == generation => session.expires_at,
                _ => return,
            }
        };
        self.inner.emit(CloudEvent::SessionNeeded {
            reason: "unauthenticated",
            expires_at: Some(expires_at),
        });
    }
}

/// Zero-DOM check whether a serialized JSON object's top-level `"t"` field
/// equals `expected` (avoids building a `serde_json::Value` tree per outbox frame).
pub(crate) fn frame_type_is(frame: &str, expected: &str) -> bool {
    enum Field {
        Type,
        Other,
    }
    impl<'de> serde::Deserialize<'de> for Field {
        fn deserialize<D: serde::Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
            struct Visit;
            impl serde::de::Visitor<'_> for Visit {
                type Value = Field;
                fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                    f.write_str("a JSON field name")
                }
                fn visit_str<E: serde::de::Error>(self, v: &str) -> Result<Self::Value, E> {
                    Ok(if v == "t" { Field::Type } else { Field::Other })
                }
            }
            d.deserialize_identifier(Visit)
        }
    }
    struct Check<'a>(&'a str);
    impl<'de> serde::de::DeserializeSeed<'de> for Check<'_> {
        type Value = bool;
        fn deserialize<D: serde::Deserializer<'de>>(self, d: D) -> Result<Self::Value, D::Error> {
            struct Visit<'a>(&'a str);
            impl<'de> serde::de::Visitor<'de> for Visit<'_> {
                type Value = bool;
                fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                    f.write_str("a JSON object")
                }
                fn visit_map<A: serde::de::MapAccess<'de>>(
                    self,
                    mut map: A,
                ) -> Result<Self::Value, A::Error> {
                    struct StrEq<'a>(&'a str);
                    impl<'de> serde::de::DeserializeSeed<'de> for StrEq<'_> {
                        type Value = bool;
                        fn deserialize<D: serde::Deserializer<'de>>(
                            self,
                            d: D,
                        ) -> Result<Self::Value, D::Error> {
                            struct V<'a>(&'a str);
                            impl<'de> serde::de::Visitor<'de> for V<'_> {
                                type Value = bool;
                                fn expecting(
                                    &self,
                                    f: &mut std::fmt::Formatter<'_>,
                                ) -> std::fmt::Result {
                                    f.write_str("a JSON value")
                                }
                                fn visit_str<E: serde::de::Error>(
                                    self,
                                    v: &str,
                                ) -> Result<bool, E> {
                                    Ok(v == self.0)
                                }
                                fn visit_bool<E>(self, _: bool) -> Result<bool, E> {
                                    Ok(false)
                                }
                                fn visit_i64<E>(self, _: i64) -> Result<bool, E> {
                                    Ok(false)
                                }
                                fn visit_u64<E>(self, _: u64) -> Result<bool, E> {
                                    Ok(false)
                                }
                                fn visit_f64<E>(self, _: f64) -> Result<bool, E> {
                                    Ok(false)
                                }
                                fn visit_unit<E>(self) -> Result<bool, E> {
                                    Ok(false)
                                }
                                fn visit_seq<S: serde::de::SeqAccess<'de>>(
                                    self,
                                    mut seq: S,
                                ) -> Result<bool, S::Error> {
                                    while seq.next_element::<serde::de::IgnoredAny>()?.is_some() {}
                                    Ok(false)
                                }
                                fn visit_map<M: serde::de::MapAccess<'de>>(
                                    self,
                                    mut m: M,
                                ) -> Result<bool, M::Error> {
                                    while m
                                        .next_entry::<serde::de::IgnoredAny, serde::de::IgnoredAny>(
                                        )?
                                        .is_some()
                                    {}
                                    Ok(false)
                                }
                            }
                            d.deserialize_any(V(self.0))
                        }
                    }
                    let mut matched = false;
                    while let Some(key) = map.next_key::<Field>()? {
                        match key {
                            Field::Type => {
                                matched = map.next_value_seed(StrEq(self.0))?;
                            }
                            Field::Other => {
                                map.next_value::<serde::de::IgnoredAny>()?;
                            }
                        }
                    }
                    Ok(matched)
                }
            }
            d.deserialize_map(Visit(self.0))
        }
    }
    let mut de = serde_json::Deserializer::from_str(frame);
    serde::de::DeserializeSeed::deserialize(Check(expected), &mut de).unwrap_or(false)
}
