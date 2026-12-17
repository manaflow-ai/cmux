use cmux_remote_protocol::{RelayPermission, RelayRole, RelayTicketClaims};
use std::cell::RefCell;
use std::collections::HashMap;

use worker::{Date, Env, Headers, Method, Request, Response, Result};

use crate::auth::{DEFAULT_TICKET_ISSUER, MAX_TICKET_BYTES, verify_ticket_claims};
use crate::placement::{
    HOME_HEADER, HOME_PATH, REGION_HEADER, hint_of, home_from_lookup, is_region, slot_object_name,
};
use crate::wire::{valid_circuit_id, valid_opaque_identifier, websocket_upgrade};

const MAX_SLOT_ID_BYTES: usize = 128;

/// The commit this Worker was built from, set at deploy with
/// `wrangler deploy --var CMUX_SOURCE_REVISION:<sha>` (.github/workflows/cloudflare-relay.yml).
/// A deploy that does not set it answers `unknown`.
const SOURCE_REVISION_VAR: &str = "CMUX_SOURCE_REVISION";

#[derive(Debug, Clone, Copy)]
enum AdmissionRoute<'a> {
    DaemonControl { slot: &'a str },
    ClientControl { slot: &'a str },
    Circuit { circuit: &'a str },
}

pub(crate) async fn route(request: Request, env: Env) -> Result<Response> {
    let path = request.path();
    if path == "/healthz" {
        return Response::ok("ok");
    }
    if path == "/version" {
        let revision = env.var(SOURCE_REVISION_VAR).map(|value| value.to_string()).ok();
        return Response::from_json(&version_body(revision.as_deref()));
    }
    if request.method() != Method::Get {
        return Response::error("Method not allowed", 405);
    }
    // Staging only: the far-viewer placement probe, unauthenticated and bounded (`crate::diag`).
    if path == crate::diag::PROBE_ROUTE && crate::diag::enabled(&env) {
        return crate::diag::probe(&request, &env).await;
    }
    if !websocket_upgrade(&request)? {
        return Response::error("WebSocket upgrade required", 426);
    }

    let segments: Vec<_> = path.split('/').filter(|part| !part.is_empty()).collect();
    let admission = match segments.as_slice() {
        ["v1", "slots", slot, "control"] if valid_opaque_identifier(slot, MAX_SLOT_ID_BYTES) => {
            AdmissionRoute::DaemonControl { slot }
        }
        ["v1", "slots", slot, "connect"] if valid_opaque_identifier(slot, MAX_SLOT_ID_BYTES) => {
            AdmissionRoute::ClientControl { slot }
        }
        ["v1", "circuits", circuit] if valid_circuit_id(circuit) => {
            AdmissionRoute::Circuit { circuit }
        }
        _ => return Response::error("Not found", 404),
    };

    let Some(claims) = authorized_at_edge(&request, &env, admission)? else {
        return Response::error("Unauthorized", 401);
    };

    match admission {
        AdmissionRoute::DaemonControl { slot } | AdmissionRoute::ClientControl { slot } => {
            // The caller's place (the viewer's on a connect, the daemon's on a control socket) goes to the
            // slot beside the request, never from the caller: what it sent is dropped.
            // The runtime's request is immutable (`headers_mut` on it is an error, a 500 on every Register and
            // Connect: cmux#54175 on staging 11-25 22:06Z); the slot gets a mutable copy.
            let caller = hint_of(&request);
            // The slot lives where its daemon registered from (`crate::placement`), whoever reached
            // it first: a daemon socket records its edge's region, and every socket goes to the
            // object placed there.
            let daemon = match admission {
                AdmissionRoute::DaemonControl { .. } => caller,
                _ => None,
            };
            let home = match slot_home(&env, slot, daemon).await {
                Ok(home) => home,
                Err(error) => {
                    worker::console_error!("slot home lookup failed: {error}");
                    let headers = Headers::new();
                    headers.set("Retry-After", "1")?;
                    return Ok(Response::error("Slot home unavailable", 503)?.with_headers(headers));
                }
            };
            let mut request = request.clone_mut()?;
            let headers = request.headers_mut()?;
            headers.delete(REGION_HEADER)?;
            headers.delete(HOME_HEADER)?;
            if let Some(region) = caller {
                headers.set(REGION_HEADER, region)?;
            }
            if let Some(home) = home {
                headers.set(HOME_HEADER, home)?;
            }
            let namespace = env.durable_object("RELAY_SLOTS")?;
            let id = namespace.id_from_name(&slot_object_name(slot, home))?;
            let stub = match (home, admission, caller) {
                (Some(home), _, _) => id.get_stub_with_location_hint(home)?,
                (None, AdmissionRoute::DaemonControl { .. }, Some(hint)) => {
                    id.get_stub_with_location_hint(hint)?
                }
                _ => id.get_stub()?,
            };
            stub.fetch_with_request(request).await
        }
        AdmissionRoute::Circuit { circuit } => {
            let namespace = env.durable_object("RELAY_CIRCUITS")?;
            let id = namespace.id_from_string(circuit)?;
            // The first end to join creates the object, near the viewer when the ticket names a region.
            // The hint is ignored once the object exists.
            let stub = match claims.region.as_deref().filter(|region| is_region(region)) {
                Some(region) => id.get_stub_with_location_hint(region)?,
                None => id.get_stub()?,
            };
            stub.fetch_with_request(request).await
        }
    }
}

/// How long this isolate reuses a slot's home for a Connect before asking the slot again.
const HOME_CACHE_MS: u64 = 30_000;
const HOME_CACHE_ENTRIES: usize = 4_096;

thread_local! {
    /// Homes this isolate has read, by slot, so a Connect usually skips the lookup. Only a home is
    /// kept, never its absence: a slot whose daemon has not registered yet is asked again.
    static HOMES: RefCell<HashMap<String, (&'static str, u64)>> = RefCell::new(HashMap::new());
}

/// The home of `slot`, recording `daemon` (the region of a daemon socket's edge) in the slot's
/// first object, which keeps it (`crate::placement::next_home`). A Connect reuses a home this
/// isolate read in the last [`HOME_CACHE_MS`].
async fn slot_home(
    env: &Env,
    slot: &str,
    daemon: Option<&'static str>,
) -> Result<Option<&'static str>> {
    let now_ms = Date::now().as_millis();
    if daemon.is_none()
        && let Some(home) = HOMES.with_borrow(|homes| {
            homes
                .get(slot)
                .filter(|(_, at)| now_ms.saturating_sub(*at) < HOME_CACHE_MS)
                .map(|(home, _)| *home)
        })
    {
        return Ok(Some(home));
    }
    let stub = env.durable_object("RELAY_SLOTS")?.id_from_name(slot)?.get_stub()?;
    let url = match daemon {
        Some(daemon) => format!("https://relay.internal{HOME_PATH}?daemon={daemon}"),
        None => format!("https://relay.internal{HOME_PATH}"),
    };
    let mut response = stub.fetch_with_request(Request::new(&url, Method::Post)?).await?;
    let status = response.status_code();
    let body = if status == 200 { response.text().await? } else { String::new() };
    let Some(home) = home_from_lookup(status, &body) else {
        return Err(worker::Error::RustError(format!("slot home: {status}")));
    };
    HOMES.with_borrow_mut(|homes| match home {
        Some(home) => {
            if homes.len() >= HOME_CACHE_ENTRIES {
                homes.clear();
            }
            homes.insert(slot.to_owned(), (home, now_ms));
        }
        None => {
            homes.remove(slot);
        }
    });
    Ok(home)
}

/// GET /version: what the deploy healthcheck compares with the commit it shipped.
fn version_body(revision: Option<&str>) -> serde_json::Value {
    let revision = revision.filter(|value| is_commit_sha(value)).unwrap_or("unknown");
    serde_json::json!({ "service": "cmux-remote-relay", "source_revision": revision })
}

fn is_commit_sha(value: &str) -> bool {
    value.len() == 40 && value.bytes().all(|byte| matches!(byte, b'0'..=b'9' | b'a'..=b'f'))
}

fn authorized_at_edge(
    request: &Request,
    env: &Env,
    route: AdmissionRoute<'_>,
) -> Result<Option<RelayTicketClaims>> {
    let Some(ticket) = bearer_ticket(request)? else {
        return Ok(None);
    };
    let key = env.secret("CMUX_RELAY_TICKET_KEY")?.to_string();
    let issuer = env
        .var("CMUX_RELAY_TICKET_ISSUER")
        .map(|value| value.to_string())
        .unwrap_or_else(|_| DEFAULT_TICKET_ISSUER.into());
    let now = Date::now().as_millis() / 1_000;
    let Ok(claims) = verify_ticket_claims(&ticket, key.as_bytes(), &issuer, now) else {
        return Ok(None);
    };
    Ok(claims_authorize_route(&claims, route).then_some(claims))
}

fn bearer_ticket(request: &Request) -> Result<Option<String>> {
    let Some(value) = request.headers().get("Authorization")? else {
        return Ok(None);
    };
    let Some((scheme, ticket)) = value.split_once(' ') else {
        return Ok(None);
    };
    if !scheme.eq_ignore_ascii_case("bearer")
        || ticket.is_empty()
        || ticket.len() > MAX_TICKET_BYTES
        || ticket.contains(char::is_whitespace)
    {
        return Ok(None);
    }
    Ok(Some(ticket.into()))
}

fn claims_authorize_route(claims: &RelayTicketClaims, route: AdmissionRoute<'_>) -> bool {
    match route {
        AdmissionRoute::DaemonControl { slot } => {
            claims.permission == RelayPermission::Register
                && claims.role == RelayRole::Daemon
                && claims.slot == slot
        }
        AdmissionRoute::ClientControl { slot } => {
            claims.permission == RelayPermission::Connect
                && claims.role == RelayRole::Client
                && claims.slot == slot
        }
        AdmissionRoute::Circuit { circuit } => {
            claims.permission == RelayPermission::Join
                && claims.circuit.as_ref().is_some_and(|claimed| claimed.0 == circuit)
        }
    }
}

#[cfg(test)]
#[path = "routing_tests.rs"]
mod tests;
