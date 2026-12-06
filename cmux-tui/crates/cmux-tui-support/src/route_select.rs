//! Route candidate selection and racing shared between `remote_runtime` and `cmux-tui-link`'s
//! `carrier`.

use std::collections::BTreeMap;
use std::fmt;
use std::sync::atomic::{AtomicUsize, Ordering};

use anyhow::anyhow;
use async_trait::async_trait;
use cmux_remote::crypto::AuthKind;
use cmux_remote::first_dial::DialStop;
use cmux_remote::provider::{
    ConnectRequest, ProviderError, ProviderRegistry, SupportedClientAuthModes, TransportProvider,
    sanitized_route,
};
use cmux_remote_protocol::{LanePolicy, SessionId};
use url::Url;

pub mod route_race;
pub use route_race::{RouteOrder, RouteRace};

#[derive(Clone, PartialEq, Eq)]
pub struct ResolvedRouteCandidate {
    pub endpoint: Url,
    pub routing: BTreeMap<String, String>,
    supported_client_auth: SupportedClientAuthModes,
}

impl fmt::Debug for ResolvedRouteCandidate {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        let routing_keys = self.routing.keys().map(String::as_str).collect::<Vec<_>>();
        formatter
            .debug_struct("ResolvedRouteCandidate")
            .field("endpoint", &sanitized_route(&self.endpoint))
            .field("routing_keys", &routing_keys)
            .field("supported_client_auth", &self.supported_client_auth)
            .finish()
    }
}

impl ResolvedRouteCandidate {
    pub fn resolve(
        endpoint: Url,
        routing: BTreeMap<String, String>,
        providers: &ProviderRegistry,
    ) -> Result<Self, ProviderError> {
        if endpoint.scheme() == "ssh" {
            ssh_bootstrap_destination(&endpoint).map_err(|_| {
                ProviderError::Configuration("SSH route is not a safe OpenSSH destination".into())
            })?;
        }
        let supported_client_auth = providers.supported_client_auth(endpoint.scheme())?;
        Ok(Self { endpoint, routing, supported_client_auth })
    }

    /// A route that `provider` dials, outside any registry.
    pub fn for_provider(endpoint: Url, provider: &dyn TransportProvider) -> Self {
        Self {
            endpoint,
            routing: BTreeMap::new(),
            supported_client_auth: provider.supported_client_auth(),
        }
    }

    pub fn supported_client_auth(&self) -> SupportedClientAuthModes {
        self.supported_client_auth
    }

    pub fn supports_client_auth(&self, auth: AuthKind) -> bool {
        self.supported_client_auth.supports(auth)
    }

    #[cfg(any(test, feature = "test-support"))]
    pub fn with_supported_client_auth_for_test(
        endpoint: Url,
        routing: BTreeMap<String, String>,
        supported_client_auth: SupportedClientAuthModes,
    ) -> Self {
        Self { endpoint, routing, supported_client_auth }
    }
}

pub fn ssh_bootstrap_destination(endpoint: &Url) -> anyhow::Result<(String, Option<u16>)> {
    if endpoint.password().is_some() {
        return Err(anyhow!("passwords are not allowed in SSH URLs; use SSH authentication"));
    }
    if !matches!(endpoint.path(), "" | "/")
        || endpoint.query().is_some()
        || endpoint.fragment().is_some()
    {
        return Err(anyhow!("SSH routes cannot contain a path, query, or fragment"));
    }
    let host = match endpoint.host().ok_or_else(|| anyhow!("SSH endpoint is missing a host"))? {
        url::Host::Domain(host) => host.to_string(),
        url::Host::Ipv4(host) => host.to_string(),
        url::Host::Ipv6(host) => host.to_string(),
    };
    let username = endpoint.username();
    let destination = if username.is_empty() { host } else { format!("{username}@{host}") };
    if destination.starts_with('-') {
        return Err(anyhow!("SSH destination cannot begin with an option prefix"));
    }
    Ok((destination, endpoint.port()))
}

pub fn normalize_carrier_endpoint(mut endpoint: Url) -> anyhow::Result<Url> {
    if matches!(endpoint.scheme(), "ws" | "wss") && matches!(endpoint.path(), "" | "/") {
        endpoint.set_path("/v1/link");
    }
    Ok(endpoint)
}

pub fn connect_request(
    candidate: &ResolvedRouteCandidate,
    session: SessionId,
    lane_policy: LanePolicy,
) -> anyhow::Result<ConnectRequest> {
    Ok(ConnectRequest {
        endpoint: normalize_carrier_endpoint(candidate.endpoint.clone())?,
        session,
        lane_policy,
        routing: candidate.routing.clone(),
    })
}

/// A route attempt's error type, as the route runner needs it.
pub trait RouteFailure: Sized + Send {
    fn terminal(message: String) -> Self;
    fn summary(&self) -> String;
    fn all_failed(failures: Vec<String>, last: Option<Self>) -> Self;
}

impl RouteFailure for anyhow::Error {
    fn terminal(message: String) -> Self {
        anyhow!(message)
    }

    fn summary(&self) -> String {
        format!("{self:#}")
    }

    fn all_failed(failures: Vec<String>, _last: Option<Self>) -> Self {
        anyhow!("all remote route candidates failed: {}", failures.join("; "))
    }
}

pub enum InitialRouteAttemptError<E = anyhow::Error> {
    Route { error: E, retryable: bool },
    Fatal(E),
}

#[derive(Debug)]
pub struct InitialRouteSelectionError<E = anyhow::Error> {
    pub error: E,
    pub retryable: bool,
}

impl<E> InitialRouteSelectionError<E> {
    pub fn terminal(error: E) -> Self {
        Self { error, retryable: false }
    }
}

impl From<DialStop> for InitialRouteSelectionError {
    fn from(stop: DialStop) -> Self {
        Self { error: anyhow!("{stop}"), retryable: matches!(stop, DialStop::NetworkChanged) }
    }
}

impl<E: fmt::Display> fmt::Display for InitialRouteSelectionError<E> {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        self.error.fmt(formatter)
    }
}

#[async_trait]
pub trait InitialRouteAttempt<T: Send, E: Send = anyhow::Error>: Sync {
    async fn bootstrap_ssh(
        &self,
        endpoint: &Url,
        upgrade: bool,
    ) -> Result<(), InitialRouteAttemptError<E>>;
    async fn connect(
        &self,
        index: usize,
        request: ConnectRequest,
    ) -> Result<T, InitialRouteAttemptError<E>>;
}

pub async fn select_initial_route<T: Send, E: RouteFailure>(
    routes: &[ResolvedRouteCandidate],
    session: SessionId,
    lane_policy: LanePolicy,
    auth: AuthKind,
    upgrade: bool,
    attempt: &impl InitialRouteAttempt<T, E>,
) -> Result<T, InitialRouteSelectionError<E>> {
    select_initial_route_from(
        routes,
        RouteOrder::default(),
        session,
        lane_policy,
        auth,
        upgrade,
        attempt,
    )
    .await
}

pub async fn select_initial_route_from<T: Send, E: RouteFailure>(
    routes: &[ResolvedRouteCandidate],
    order: RouteOrder,
    session: SessionId,
    lane_policy: LanePolicy,
    auth: AuthKind,
    upgrade: bool,
    attempt: &impl InitialRouteAttempt<T, E>,
) -> Result<T, InitialRouteSelectionError<E>> {
    route_race::select_routes(routes, order, session, lane_policy, auth, upgrade, attempt).await
}

#[async_trait]
pub trait ReconnectRouteAttempt<T: Send>: Send + Sync {
    async fn connect(
        &self,
        index: usize,
        request: ConnectRequest,
        auth: AuthKind,
    ) -> Result<T, ProviderError>;
}

pub async fn next_reconnect_route<T: Send>(
    next: &AtomicUsize,
    routes: &[ResolvedRouteCandidate],
    race: Option<RouteRace>,
    session: SessionId,
    lane_policy: LanePolicy,
    auth: AuthKind,
    attempt: &impl ReconnectRouteAttempt<T>,
) -> Result<T, ProviderError> {
    next_reconnect_route_skipping(next, routes, None, race, session, lane_policy, auth, attempt)
        .await
}

#[allow(clippy::too_many_arguments)]
pub async fn next_reconnect_route_skipping<T: Send>(
    next: &AtomicUsize,
    routes: &[ResolvedRouteCandidate],
    skip: Option<usize>,
    race: Option<RouteRace>,
    session: SessionId,
    lane_policy: LanePolicy,
    auth: AuthKind,
    attempt: &impl ReconnectRouteAttempt<T>,
) -> Result<T, ProviderError> {
    let from = if race.is_some() {
        next.load(Ordering::Relaxed)
    } else {
        next.fetch_add(1, Ordering::Relaxed)
    };
    let Some(start) = from.checked_rem(routes.len()) else {
        return Err(ProviderError::Configuration("no reconnect routes configured".into()));
    };
    let selected = route_race::select_reconnect_routes_skipping(
        routes,
        start,
        skip,
        race,
        session,
        lane_policy,
        auth,
        attempt,
    )
    .await;
    match selected {
        Ok((index, group)) => {
            next.store(index.saturating_add(1), Ordering::Relaxed);
            Ok(group)
        }
        Err(error) => {
            if race.is_some() {
                next.store(start.saturating_add(1), Ordering::Relaxed);
            }
            Err(error)
        }
    }
}
