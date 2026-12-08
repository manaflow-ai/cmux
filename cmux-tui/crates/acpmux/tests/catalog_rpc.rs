//! `catalog.refresh` and `catalog.changed` over a client connection, and the
//! curated models in `_acpmux/models` and `_acpmux/harnesses`.

#[path = "support/daemon_env.rs"]
mod daemon_env;
// This process runs stand-in agents (the fake agents under tests/).
const HERMETIC: daemon_env::Process = daemon_env::Process::stand_in();

use acpmux::catalog::{FetchOutcome, Fetcher};
use acpmux::config::{Config, StoreMode};
use acpmux::hub::Hub;
use acpmux::rpc::Message;
use acpmux::server::{Origin, serve_connection_with};
use futures::future::BoxFuture;
use serde_json::{Value, json};
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::mpsc;

const FAKE: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");

struct Once(Value);

impl Fetcher for Once {
    fn fetch<'a>(&'a self, _etag: Option<&'a str>) -> BoxFuture<'a, Result<FetchOutcome, String>> {
        let body = serde_json::to_vec(&self.0).unwrap_or_default();
        Box::pin(async move { Ok(FetchOutcome::Body { body, etag: Some("\"v-next\"".into()) }) })
    }
}

fn hub() -> Arc<Hub> {
    let mut cfg: Config = serde_json::from_value(json!({
        "harnesses": {"fcodex": {"argv": ["python3", FAKE], "family": "codex"}},
        "defaultHarness": "fcodex",
    }))
    .unwrap();
    cfg.store.mode = StoreMode::Memory;
    let store = acpmux::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    Hub::new(cfg, store)
}

struct Client {
    tx: mpsc::Sender<String>,
    rx: mpsc::Receiver<String>,
    next: u64,
    notes: Vec<Value>,
}

impl Client {
    fn connect(hub: &Arc<Hub>) -> Self {
        let (tx, in_rx) = mpsc::channel(64);
        let (out_tx, rx) = mpsc::channel(4096);
        tokio::spawn(serve_connection_with(hub.clone(), in_rx, out_tx, Origin::LocalApp));
        Self { tx, rx, next: 1, notes: Vec::new() }
    }

    async fn call(&mut self, m: &str, params: Value) -> Value {
        let id = self.next;
        self.next += 1;
        self.tx.send(Message::request(id as i64, m, params).to_line()).await.unwrap();
        loop {
            let v = self.recv().await;
            if v.get("id") == Some(&json!(id)) {
                return v["result"].clone();
            }
            self.notes.push(v);
        }
    }

    async fn recv(&mut self) -> Value {
        let line =
            tokio::time::timeout(Duration::from_secs(20), self.rx.recv()).await.unwrap().unwrap();
        serde_json::from_str(&line).unwrap()
    }

    async fn notification(&mut self, m: &str) -> Value {
        if let Some(i) = self.notes.iter().position(|n| n["method"] == m) {
            return self.notes.remove(i)["params"].clone();
        }
        loop {
            let v = self.recv().await;
            if v["method"] == m {
                return v["params"].clone();
            }
        }
    }
}

#[tokio::test]
async fn a_refresh_announces_the_new_catalog_to_every_connection() {
    let hub = hub();
    let dir = std::env::temp_dir().join(format!("acpmux-catalog-rpc-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    let next = json!({"schemaVersion": 1, "generatedAt": "2099-01-01T00:00:00.000Z", "source": "live",
        "harnesses": [{"id": "codex", "name": "Codex", "brand": "openai", "families": ["codex"], "modelSource": "catalog", "models": [
            {"id": "gpt-curated", "ref": "openai/gpt-curated", "name": "GPT Curated", "shortName": "Curated", "provider": "openai", "fast": true}]}],
        "models": {"openai/gpt-curated": {"name": "GPT Curated", "contextWindow": 400000}},
        "providers": {"openai": {"name": "OpenAI"}},
        "searchWords": {"efforts": {"xhigh": ["ludicrous"]}, "models": {"gpt-curated": ["curio"]}}});
    hub.catalog.attach(dir.clone(), Some(Arc::new(Once(next))));
    let mut watcher = Client::connect(&hub);
    let mut caller = Client::connect(&hub);
    // Both connections are up before the change.
    watcher.call("_acpmux/status", json!({})).await;

    let before = caller.call("_acpmux/models", json!({})).await;
    assert_eq!(before["catalog"]["delivery"], "bundled", "{before}");

    let reply = caller.call(acpmux::catalog::RPC_REFRESH, json!({})).await;
    assert_eq!(reply["changed"], true, "{reply}");
    assert_eq!(reply["schemaVersion"], 1);
    assert_eq!(reply["generatedAt"], "2099-01-01T00:00:00.000Z");
    let event = watcher.notification(acpmux::catalog::EVENT_CHANGED).await;
    assert_eq!(event["generatedAt"], "2099-01-01T00:00:00.000Z", "{event}");
    let got = caller.call(acpmux::catalog::RPC_GET, json!({})).await;
    assert_eq!(got["catalog"]["harnesses"][0]["models"][0]["id"], "gpt-curated", "{got}");
    // The picker's search words reach the page with the catalog (webviews modelQuery.ts).
    assert_eq!(
        got["catalog"]["searchWords"],
        json!({"efforts": {"xhigh": ["ludicrous"]}, "models": {"gpt-curated": ["curio"]}}),
        "{got}"
    );

    let models = caller.call("_acpmux/models", json!({})).await;
    let fcodex = models["harnesses"]
        .as_array()
        .unwrap()
        .iter()
        .find(|h| h["harness"] == "fcodex")
        .unwrap()
        .clone();
    assert_eq!(fcodex["models"][0]["id"], "gpt-curated", "{models}");
    assert_eq!(fcodex["models"][0]["curated"], true);
    assert_eq!(fcodex["models"][0]["fast"], true);
    assert_eq!(fcodex["models"][0]["contextWindow"], 400000);
    assert_eq!(fcodex["catalog"]["id"], "codex");
    assert_eq!(models["catalog"]["delivery"], "fetched");

    let harnesses = caller.call("_acpmux/harnesses", json!({})).await;
    assert_eq!(harnesses["catalog"]["harnesses"][0]["profiles"], json!(["fcodex"]), "{harnesses}");
    let _ = std::fs::remove_dir_all(&dir);
}

/// cx-miuo: a Claude Code session's model choices (its `configOptions`
/// model select, which the pane must show) come from the bundled catalog,
/// not a hand list, so every Claude release it names is offered before
/// Claude Code's own list answers.
#[tokio::test]
async fn a_claude_session_offers_every_catalog_claude_model() {
    let fake_claude = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_claude.py");
    let mut cfg: Config = serde_json::from_value(json!({
        "harnesses": {"fakeclaude": {"argv": ["python3", fake_claude], "kind": "claude-stdio"}},
        "defaultHarness": "fakeclaude",
    }))
    .unwrap();
    cfg.store.mode = StoreMode::Memory;
    let store = acpmux::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);
    let mut c = Client::connect(&hub);
    c.call("initialize", json!({"protocolVersion": 1, "clientInfo": {"name": "test"}})).await;

    let new =
        c.call("session/new", json!({"cwd": env!("CARGO_MANIFEST_DIR"), "mcpServers": []})).await;
    let offered: Vec<String> = new["configOptions"]
        .as_array()
        .into_iter()
        .flatten()
        .find(|option| option["id"] == "model")
        .and_then(|option| option["options"].as_array())
        .into_iter()
        .flatten()
        .filter_map(|choice| choice["value"].as_str().map(str::to_owned))
        .collect();

    let catalog =
        acpmux::catalog::schema::parse(acpmux::catalog::BUNDLED.inflate().as_bytes()).unwrap();
    let claude = catalog.harnesses.iter().find(|h| h.id == "claude").unwrap();
    for model in &claude.models {
        assert!(offered.contains(&model.id), "{} is not offered: {offered:?} ({new})", model.id);
    }
    // Besides Claude Code's own aliases, nothing the catalog does not name.
    let aliases = ["default", "opus", "opus[1m]", "opusplan", "sonnet", "sonnet[1m]", "haiku"];
    for id in &offered {
        assert!(
            aliases.contains(&id.as_str()) || claude.models.iter().any(|m| &m.id == id),
            "{id} is offered but the catalog does not name it: {offered:?}"
        );
    }
    assert_eq!(offered.first().map(String::as_str), Some("default"), "{offered:?}");
}

/// The daemon reads its model list only from the cmux catalog servers, which wrap models.dev
/// (web/services/model-catalog, scripts/models/scout.ts), and never from models.dev itself (user
/// 2026-12-06: "ensure we don't talk directly to models.dev but we talk to cmux.com which should
/// wrap models.dev"). The catalog is wired as the daemon wires it, and every request a gated
/// client sends goes to the capture server (`cmux_egress::capture`), which records its host. The
/// gate's audit also keeps the hosts it refused, so a host taken off the allowlist still counts.
#[tokio::test]
async fn a_catalog_refresh_reads_only_the_cmux_catalog_servers() {
    cmux_egress::capture::install().unwrap();
    let hub = hub();
    let dir = std::env::temp_dir().join(format!("acpmux-catalog-hosts-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    hub.catalog.attach_daemon(dir.clone());
    let mut caller = Client::connect(&hub);

    let reply = caller.call(acpmux::catalog::RPC_REFRESH, json!({})).await;
    // The capture server answers `200 {}`, which is not a catalog: the bundled copy stays.
    assert!(reply.get("error").is_some(), "{reply}");
    assert_eq!(reply["delivery"], "bundled", "{reply}");

    let hosts: std::collections::BTreeSet<String> = cmux_egress::capture::requests()
        .into_iter()
        .map(|r| r.host)
        .chain(cmux_egress::audit().into_iter().map(|e| e.host))
        .collect();
    assert!(hosts.contains("cloud-api.cmux.dev"), "the catalog is read from cmux: {hosts:?}");
    let cmux = ["cloud-api.cmux.dev", "cmux.com"];
    let other: Vec<&String> = hosts.iter().filter(|h| !cmux.contains(&h.as_str())).collect();
    assert!(other.is_empty(), "a catalog refresh reached {other:?}, not only the cmux catalog");
    let _ = std::fs::remove_dir_all(&dir);
}
