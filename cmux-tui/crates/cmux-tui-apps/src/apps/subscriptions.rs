//! Current stream authority and the fixed, verified-provider inventory invalidation carrier.

use cmux_app_host::ToHost;
use serde_json::{Value, json};

use super::grants::{Decision, ScopeTable};
use super::provider::{ProviderClaim, hosting_app_connection};
use super::supervisor::{ApiError, Host, HostKey, HostState, Inner, Out, Supervisor};

pub const AGENT_INVENTORY_INVALIDATION_CAPABILITY: &str = "agent-cli-app-invalidation-v1";
pub(super) const INVENTORY_STREAM: &str = "agent_cli.changed";
/// The person typed in a terminal (`server/activity/input_signal.rs`): a stream with a body, under its own scope.
pub const TERMINAL_INPUT_STREAM: &str = crate::input_signal::STREAM;
/// `apps-provider-changed {family}`: a provider tells readable subscribers its family changed.
pub const PROVIDER_CHANGED_CAPABILITY: &str = "app-provider-changed-v1";

/// The read op `cmux-app-host/schema/v2/events.json` names for `stream`: an app hears the stream
/// only when it may call that op. `None` for a stream the table does not declare.
#[cfg(any(test, feature = "test-support"))]
pub fn declared_reads(stream: &str) -> Option<&'static str> {
    declared(stream).map(|(reads, _)| reads)
}

/// The `reads` op and its `readsParams` (`Null` when the table names none): `github.changed`
/// reads `integration.request` with `{provider: "github", method: "GET"}`, so it needs
/// `integration:github:read`, not any integration grant.
pub fn declared(stream: &str) -> Option<(&'static str, &'static Value)> {
    declared_event(stream).map(|(reads, params, _)| (reads, params))
}

/// A stream with a body (`body` in the table, such as `terminal.input`) names its own `scope`, the
/// one scope an app needs to hear it (`stream_readable`); `None` for an invalidation stream.
pub fn own_scope(stream: &str) -> Option<&'static str> {
    declared_event(stream).and_then(|(_, _, own)| own)
}

#[allow(clippy::type_complexity)]
fn declared_event(stream: &str) -> Option<(&'static str, &'static Value, Option<&'static str>)> {
    static TABLE: std::sync::OnceLock<
        std::collections::HashMap<String, (String, Value, Option<String>)>,
    > = std::sync::OnceLock::new();
    TABLE
        .get_or_init(|| {
            let table: Value = serde_json::from_str(
                &cmux_embed::packed_str!(include_str!(
                    "../../../cmux-app-host/schema/v2/events.json"
                ))
                .inflate(),
            )
            .unwrap_or_default();
            table
                .get("events")
                .and_then(Value::as_object)
                .map(|events| {
                    events
                        .iter()
                        .filter_map(|(name, event)| {
                            Some((
                                name.clone(),
                                (
                                    event.get("reads").and_then(Value::as_str)?.to_string(),
                                    event.get("readsParams").cloned().unwrap_or(Value::Null),
                                    event
                                        .get("body")
                                        .and(event.get("scope").and_then(Value::as_str))
                                        .map(str::to_string),
                                ),
                            ))
                        })
                        .collect()
                })
                .unwrap_or_default()
        })
        .get(stream)
        .map(|(reads, params, own)| (reads.as_str(), params, own.as_deref()))
}

/// A sequence belongs to this supervisor boot and its current provider connection.
#[derive(Default)]
pub(super) struct InventoryDemand {
    provider: Option<u64>,
    enabled: bool,
    sequence: u64,
    exhausted: bool,
}

impl InventoryDemand {
    pub(super) fn snapshot(&self) -> Value {
        json!({"sequence":self.sequence,"enabled":self.enabled && !self.exhausted})
    }
}

impl Supervisor {
    /// An app subscribed to [`TERMINAL_INPUT_STREAM`] (`Out::InputDemand`): the router counts the
    /// person's typing from now on and hands each throttled body here; true when an app heard it.
    pub(super) fn arm_input_demand(&self) {
        let me = self.me.clone();
        self.router.input_demand(Box::new(move |body| {
            me.upgrade().is_some_and(|me| me.publish_heard(TERMINAL_INPUT_STREAM, body))
        }));
    }

    /// A saved subscription cannot outlive current install, manifest, grant or host facts.
    pub(super) fn stream_readable(inner: &Inner, key: &HostKey, host: &Host, stream: &str) -> bool {
        if host.process.is_none()
            || !matches!(host.state, HostState::Starting | HostState::Running)
            || !inner.mirror.apps.get(&key.app).is_some_and(|r| r.installed && r.enabled)
        {
            return false;
        }
        // An invalidation stream is `<family>.changed`; a stream with a body (`terminal.input`)
        // is any name the table declares.
        let family = stream.strip_suffix(".changed").filter(|s| !s.is_empty());
        if family.is_none() && declared(stream).is_none() {
            return false;
        }
        let grant = Self::grant_for(inner, key);
        let table = ScopeTable::get();
        let allowed = |op: &str, params: &Value| {
            matches!(table.check(op, params, &grant), Decision::Allow(_))
                && matches!(table.check(op, params, &host.grant), Decision::Allow(_))
        };
        // An extension signal source's stream (`signal_sources.rs`): its scope, or its own app.
        if let Some(source) = Self::signal_source_for_stream(inner, stream) {
            return !key.preview && key.app == source.app
                || grant.scopes.contains(&source.scope)
                    && host.grant.scopes.contains(&source.scope);
        }
        // A stream the SDKs' table declares is readable with its `reads` op and `readsParams`
        // (`theme.changed` reads `settings.get`); a provider family's stream, with that family's
        // list or get.
        // A stream with a body under its own scope (`terminal.input`, `terminal_typing:read`) is
        // readable with that scope alone, in both grants: the one scope the SDKs' manifest
        // builders ask for (`Event.scope`, `scopeFor`), never its `reads` op's as well.
        if let Some(own) = own_scope(stream) {
            return grant.scopes.contains(own) && host.grant.scopes.contains(own);
        }
        match (declared(stream), family) {
            (Some((op, params)), _) => allowed(op, params),
            (None, Some(family)) => ["list", "get"]
                .iter()
                .any(|verb| allowed(&format!("{family}.{verb}"), &Value::Null)),
            (None, None) => false,
        }
    }

    /// Recomputed at every emitted lifecycle boundary, including an otherwise empty output list.
    pub(super) fn inventory_demand_locked(inner: &mut Inner) -> Option<Out> {
        let provider =
            inner.providers.get("agent_cli").copied().filter(|id| inner.sinks.contains_key(id));
        let enabled = provider.is_some()
            && inner.hosts.iter().any(|(key, host)| {
                Self::stream_readable(inner, key, host, INVENTORY_STREAM)
                    && host.subs.values().any(|stream| stream == INVENTORY_STREAM)
            });
        let demand = &mut inner.inventory_demand;
        if demand.exhausted || (demand.provider == provider && demand.enabled == enabled) {
            return None;
        }
        let Some(sequence) = demand.sequence.checked_add(1) else {
            demand.exhausted = true;
            demand.enabled = false;
            return None;
        };
        demand.provider = provider;
        demand.enabled = enabled;
        demand.sequence = sequence;
        provider.map(|client| {
            Out::Client(
                client,
                json!({
                    "event":"apps-agent-inventory-demand", "sequence":sequence, "enabled":enabled,
                }),
            )
        })
    }

    /// Only the current verified non-agent provider can invalidate current readable subscribers.
    /// No event name, owner selector or payload is supplied by the provider.
    pub fn agent_inventory_changed(
        &self,
        client: u64,
        claim: ProviderClaim,
        sequence: u64,
    ) -> Result<Value, ApiError> {
        if !hosting_app_connection(&claim) {
            return Err(ApiError::new(
                "apps.provider.forbidden",
                "only the verified app provider invalidates inventory",
            ));
        }
        let (demand_event, result) = {
            let mut inner = self.inner.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            let event = Self::inventory_demand_locked(&mut inner);
            let demand = &inner.inventory_demand;
            let result = if inner.providers.get("agent_cli") != Some(&client)
                || demand.provider != Some(client)
            {
                Err(ApiError::new(
                    "apps.provider.unknown",
                    "this connection does not provide agent_cli",
                ))
            } else if demand.exhausted || !demand.enabled || demand.sequence != sequence {
                Err(ApiError::new(
                    "apps.provider.stale_demand",
                    "inventory demand is no longer current",
                ))
            } else {
                Self::publish_stream_locked(&inner, INVENTORY_STREAM, json!({}));
                Ok(json!({}))
            };
            (event, result)
        };
        self.emit(demand_event.into_iter().collect());
        result
    }

    /// The verified app's provider of `family` says its data changed: the readable subscribers of
    /// `<family>.changed` get an empty invalidation and read again (`agent_chat.changed` for the
    /// threads list). The provider names no stream, owner or payload. `agent_cli` keeps its
    /// demand-sequenced `apps-agent-inventory-changed`.
    pub fn provider_changed(
        &self,
        client: u64,
        claim: ProviderClaim,
        family: &str,
    ) -> Result<Value, ApiError> {
        if !hosting_app_connection(&claim) {
            return Err(ApiError::new(
                "apps.provider.forbidden",
                "only the verified app provider reports a change",
            ));
        }
        if family == "agent_cli" {
            return Err(ApiError::new(
                "bad-request",
                "agent_cli changes go through apps-agent-inventory-changed",
            ));
        }
        let mut inner = self.inner.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        if inner.providers.get(family) != Some(&client) {
            return Err(ApiError::new(
                "apps.provider.unknown",
                "this connection does not provide that family",
            ));
        }
        // A changed calendar makes every cached read stale before anyone reads again.
        if family == super::system_calendar::FAMILY {
            inner.system_calendar.clear();
        }
        let stream = format!("{family}.changed");
        self.signals_pushed_locked(&inner, &stream);
        Self::publish_stream_locked(&inner, &stream, json!({}));
        Ok(json!({}))
    }

    /// Host sends only queue; holding the lock orders delivery with revocation and unsubscribe.
    /// Answers how many subscriptions it was sent to.
    pub(super) fn publish_stream_locked(inner: &Inner, stream: &str, body: Value) -> usize {
        let mut sent = 0;
        for (key, host) in &inner.hosts {
            if !Self::stream_readable(inner, key, host, stream) {
                continue;
            }
            let Some(process) = &host.process else { continue };
            for (sub, _) in host.subs.iter().filter(|(_, s)| s.as_str() == stream) {
                process.send(&ToHost::Event { sub: *sub, body: body.clone() });
                sent += 1;
            }
        }
        sent
    }
}
