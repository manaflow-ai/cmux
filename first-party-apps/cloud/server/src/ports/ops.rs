//! The ops `cloud.port.list`, `cloud.port.forward`, `cloud.port.close` and
//! `cloud.browser.open`.

use super::listener::Listener;
use super::question::{PORT_WAIT, Question};
use super::{Edge, Forward, MAX_LISTENERS, TunnelError};
use crate::api::{CloudError, ControlPlane, Origin, args, codes};
use crate::link::Carrier;
use crate::link::LinkSupervisor;
use crate::ops::Server;
use crate::proxy;
use serde_json::{Map, Value, json};
use std::sync::Arc;

pub const PORT_LIMIT: &str = "cmux.cloud.port_limit";
pub const PROXY_REFUSED: &str = "cmux.cloud.proxy_refused";
pub const LISTEN_FAILED: &str = "cmux.cloud.listen_failed";
/// The machine answered that it does not carry streams to this port.
pub const PORT_REFUSED: &str = "cmux.cloud.port_refused";

pub(crate) const LIST: &str = "cloud.port.list";
pub(crate) const FORWARD: &str = "cloud.port.forward";
pub(crate) const CLOSE: &str = "cloud.port.close";
pub(crate) const BROWSER_OPEN: &str = "cloud.browser.open";

pub(crate) fn serves(name: &str) -> bool {
    matches!(name, LIST | FORWARD | CLOSE | BROWSER_OPEN)
}

/// Ops whose answer is live listener state: never replayed from the ledger
/// (a recorded `localPort` may be closed). Each is idempotent by itself:
/// one forward per (machine, port), one route per machine.
pub(crate) fn live_state_op(name: &str) -> bool {
    matches!(name, FORWARD | CLOSE | BROWSER_OPEN)
}

fn port_arg(map: &Map<String, Value>) -> Result<u16, CloudError> {
    args::int(map, "port", 1, 65_535, 1)?
        .and_then(|p| u16::try_from(p).ok())
        .ok_or_else(|| CloudError::invalid("port is required (1 to 65535)"))
}

fn scheme_arg(map: &Map<String, Value>) -> Result<&str, CloudError> {
    let scheme = args::text(map, "scheme", 16)?.unwrap_or("http");
    match scheme {
        "http" | "https" => Ok(scheme),
        _ => Err(CloudError::invalid("scheme must be http or https")),
    }
}

/// `down` also while its listener is open, when the machine refused the last connection: an address
/// that takes no bytes is not `up`. A port nothing listens on yet stays `up`, with that reason.
fn record(machine: &str, port: u16, forward: &Forward) -> Value {
    let trouble = forward.trouble.get();
    let refused = trouble.as_ref().is_some_and(|why| !why.is_the_port_itself());
    json!({
        "machine": machine,
        "port": port,
        "host": "127.0.0.1",
        "localPort": forward.local_port,
        "scheme": &forward.scheme,
        "url": format!("{}://127.0.0.1:{}/", forward.scheme, forward.local_port),
        "generation": forward.generation,
        "state": if forward.down.is_some() || refused { "down" } else { "up" },
        "reason": forward.down.clone().or_else(|| trouble.map(|why| why.to_string())),
    })
}

pub(crate) fn run<C: ControlPlane>(
    server: &mut Server<C>,
    name: &str,
    raw: &Value,
    origin: Origin,
    key: Option<&str>,
) -> Result<Value, CloudError> {
    match name {
        LIST => {
            let map = args::object(raw, &["machine"])?;
            let only =
                if map.contains_key("machine") { Some(args::id(map, "machine")?) } else { None };
            let (edge, links) = server.edge_parts();
            edge.reconcile(links);
            let forwards: Vec<Value> = edge
                .forwards
                .iter()
                .filter(|((m, _), _)| only.is_none_or(|o| o == m))
                .map(|((m, p), f)| record(m, *p, f))
                .collect();
            Ok(json!({ "forwards": forwards }))
        }
        FORWARD => {
            let map = args::object(raw, &["machine", "port", "scheme"])?;
            let machine = args::id(map, "machine")?.to_owned();
            let port = port_arg(map)?;
            let scheme = scheme_arg(map)?;
            let carrier = link(server, &machine, origin, key)?;
            let vm_kind = crate::link::ops::vm_kind(server, &machine, &carrier)?;
            let in_loop = server.attach().park_link_waits;
            let (edge, links) = server.edge_parts();
            let at = (machine.clone(), port);
            let slot = Slot::Forward(&at);
            let forward = ensure(edge, links, &carrier, slot, port, scheme, in_loop)?;
            let mut answer = record(&machine, port, forward);
            answer["vm_kind"] = json!(vm_kind);
            Ok(answer)
        }
        CLOSE => {
            let map = args::object(raw, &["machine", "port"])?;
            let machine = args::id(map, "machine")?.to_owned();
            let port = port_arg(map)?;
            let (edge, _) = server.edge_parts();
            let closed = match edge.forwards.remove(&(machine.clone(), port)) {
                Some(mut forward) => {
                    forward.close("closed");
                    true
                }
                None => false,
            };
            Ok(json!({ "machine": machine, "port": port, "closed": closed }))
        }
        BROWSER_OPEN => browser_open(server, raw, origin, key),
        _ => Err(CloudError::new(codes::UNKNOWN_OP, format!("{name} has no handler"))),
    }
}

/// The machine's carrier, connecting (and starting a paused machine) when
/// no link is up.
fn link<C: ControlPlane>(
    server: &mut Server<C>,
    machine: &str,
    origin: Origin,
    key: Option<&str>,
) -> Result<Carrier, CloudError> {
    crate::link::ops::connect(server, machine, origin, key.map(|k| format!("{k}/start")))
}

enum Slot<'a> {
    Forward(&'a (String, u16)),
    Proxy(&'a str),
}

/// The live forward or route in `slot` for `carrier`: the one that exists
/// when it is up on this link generation, else a new listener. `in_loop`: the machine's answer is
/// not waited for here (crate::ports::question).
fn ensure<'e>(
    edge: &'e mut Edge,
    links: &LinkSupervisor,
    carrier: &Carrier,
    slot: Slot<'_>,
    port: u16,
    scheme: &str,
    in_loop: bool,
) -> Result<&'e Forward, CloudError> {
    edge.reconcile(links);
    let known = edge.port_answer.take().filter(|a| a.generation == carrier.generation);
    let current = match &slot {
        Slot::Forward(at) => edge.forwards.get(*at),
        Slot::Proxy(machine) => edge.proxies.get(*machine),
    };
    let live = current.is_some_and(|f| f.down.is_none() && f.generation == carrier.generation);
    let trouble = current.filter(|_| live).map(|f| f.trouble.clone()).unwrap_or_default();
    // A new forward, or one whose last connection failed: the machine says now whether it carries it.
    if matches!(slot, Slot::Forward(_)) && (!live || trouble.get().is_some()) {
        let question =
            Question { tunnel: Arc::clone(&edge.tunnel), carrier: carrier.clone(), port };
        let answer = match known {
            Some(answer) => answer,
            None if in_loop => {
                edge.port_question = Some(question);
                return Err(CloudError::new(PORT_WAIT, "the machine is asked on a worker"));
            }
            None => question.ask(),
        };
        trouble.set(answer.trouble.clone());
        if let Some(why) = answer.trouble.filter(|why| !why.is_the_port_itself()) {
            return Err(CloudError {
                retryable: why == TunnelError::Silent,
                ..CloudError::new(
                    PORT_REFUSED,
                    format!("port {port} of machine {} was not forwarded: {why}", carrier.target),
                )
            });
        }
    }
    if !live {
        if edge.listeners() >= MAX_LISTENERS {
            return Err(CloudError::new(
                PORT_LIMIT,
                format!("at most {MAX_LISTENERS} port forwards and browser routes are open"),
            ));
        }
        let proxy_credential = match &slot {
            Slot::Forward(_) => None,
            Slot::Proxy(_) => {
                let mut bytes = [0u8; 32];
                getrandom::fill(&mut bytes).map_err(|e| {
                    CloudError::new(
                        LISTEN_FAILED,
                        format!("could not create a proxy credential: {e}"),
                    )
                })?;
                Some(bytes.iter().map(|byte| format!("{byte:02x}")).collect())
            }
        };
        let handler = match &slot {
            Slot::Forward(_) => edge.forward_handler(carrier, "localhost", port, trouble.clone()),
            Slot::Proxy(_) => proxy::handler(
                Arc::clone(&edge.tunnel),
                carrier.clone(),
                proxy_credential.clone().expect("proxy slots have a credential"),
            ),
        };
        let listener = Listener::bind(handler).map_err(|e| {
            CloudError::new(LISTEN_FAILED, format!("could not listen on 127.0.0.1: {e}"))
        })?;
        let forward = Forward {
            local_port: listener.local_addr().port(),
            listener: Some(listener),
            scheme: scheme.to_owned(),
            generation: carrier.generation,
            down: None,
            trouble,
            proxy_credential,
        };
        // Replacing a record drops (and closes) a down listener, if any.
        match &slot {
            Slot::Forward(at) => edge.forwards.insert((*at).clone(), forward),
            Slot::Proxy(machine) => edge.proxies.insert((*machine).to_owned(), forward),
        };
    }
    Ok(match slot {
        Slot::Forward(at) => &edge.forwards[at],
        Slot::Proxy(machine) => &edge.proxies[machine],
    })
}

/// `cloud.browser.open`: the proxy route a browser tab uses to reach
/// `host:port` on the machine. It opens no browser (the browser host owns
/// tabs, cloud-app.md 5.3).
fn browser_open<C: ControlPlane>(
    server: &mut Server<C>,
    raw: &Value,
    origin: Origin,
    key: Option<&str>,
) -> Result<Value, CloudError> {
    let map = args::object(raw, &["machine", "port", "host", "path"])?;
    let machine = args::id(map, "machine")?.to_owned();
    let port = port_arg(map)?;
    let host = proxy::normal_host(args::text(map, "host", 253)?.unwrap_or("localhost"));
    if !proxy::is_machine_host(&host) {
        return Err(CloudError::new(
            PROXY_REFUSED,
            format!(
                "{host} is not the Cloud machine; the browser route reaches only its localhost"
            ),
        ));
    }
    let path = args::text(map, "path", 2048)?.unwrap_or("/");
    if !path.starts_with('/') || path.chars().any(|c| c.is_control() || c.is_whitespace()) {
        return Err(CloudError::invalid("path must start with / and have no spaces"));
    }
    let carrier = link(server, &machine, origin, key)?;
    let incarnation = server.incarnation();
    let (edge, links) = server.edge_parts();
    let route = ensure(edge, links, &carrier, Slot::Proxy(&machine), port, "http", false)?;
    let password = route
        .proxy_credential
        .as_deref()
        .ok_or_else(|| CloudError::new(LISTEN_FAILED, "browser proxy route has no credential"))?;
    let authority =
        if host.contains(':') && !host.starts_with('[') { format!("[{host}]") } else { host };
    Ok(json!({
        "machine": machine,
        "proxy": {
            "kind": "http",
            "host": "127.0.0.1",
            "port": route.local_port,
            "username": "cmux",
            "password": password,
        },
        "url": format!("http://{authority}:{port}{path}"),
        "incarnation": incarnation,
        "generation": route.generation,
    }))
}
