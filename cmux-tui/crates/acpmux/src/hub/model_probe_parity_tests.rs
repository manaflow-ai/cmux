//! Picker parity: each harness's own answers, captured live and replayed by a stand-in agent,
//! reach the daemon's model catalog whole. Every model the harness lists is served, each with
//! exactly the reasoning levels the harness offers for it once selected (or names in its model
//! `_meta`), and Speed where it has one.
//!
//! The fixtures (`webviews/test/fixtures/picker-parity/<harness>.json`) are trimmed from real
//! `initialize`, `session/new` and per-model `session/set_config_option` answers on a signed-in
//! Mac (the person, 2026-12-14: "make sure ... all of the models and all of the reasoning that is
//! supposed to show up does in fact show up"). `expected` is what the harness advertised, never
//! what cmux showed. The webview half (`webviews/test/picker-parity.test.ts`) reads the same
//! files. Refresh a fixture by capturing again, not by editing `expected` to match the picker.
use super::*;
use crate::config::StoreMode;

/// Replays a fixture: `session/new` as captured, and each model selection with the options the
/// harness answered for that model (an error where it refused the selection).
const REPLAY: &str = r#"
import json, sys
fx = json.load(open(sys.argv[1]))
new = fx["sessionNew"]
model_opt = next((o for o in new.get("configOptions", []) if o.get("id") == "model" or o.get("category") == "model"), None)
def answer_for(model):
    rest = fx["selected"].get(model)
    if rest is None:
        return None
    opts = []
    if model_opt is not None:
        opts.append(dict(model_opt, currentValue=model))
    out = {"configOptions": opts + rest}
    if "models" in new:
        out["models"] = dict(new["models"], currentModelId=model)
    return out
for line in sys.stdin:
    msg = json.loads(line)
    i, m = msg.get("id"), msg.get("method")
    if i is None or m is None:
        continue
    params = msg.get("params") or {}
    if m == "initialize":
        reply = {"result": fx["initialize"]}
    elif m == "session/new":
        reply = {"result": new}
    elif m in ("session/set_config_option", "session/set_model"):
        model = params.get("value") if m == "session/set_config_option" else params.get("modelId")
        if m == "session/set_config_option" and params.get("configId") != (model_opt or {}).get("id", "model"):
            reply = {"result": {"configOptions": new.get("configOptions", [])}}
        else:
            got = answer_for(model)
            reply = {"result": got} if got is not None else {"error": {"code": -32602, "message": "refused"}}
    else:
        reply = {"result": {}}
    print(json.dumps(dict(reply, jsonrpc="2.0", id=i)), flush=True)
"#;

fn fixtures_dir() -> std::path::PathBuf {
    std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../../webviews/test/fixtures/picker-parity")
}

/// What the catalog serves for `harness` after one probe of its replayed answers.
async fn served(harness: &str, fixture: &std::path::Path, family: &str) -> Vec<Value> {
    let dir = tempfile::tempdir().unwrap();
    let script = dir.path().join("replay.py");
    std::fs::write(&script, REPLAY).unwrap();
    let mut cfg: Config = serde_json::from_value(json!({"harnesses": {harness: {
        "argv": ["python3", script, fixture], "family": family,
    }}}))
    .unwrap();
    cfg.store.mode = StoreMode::Memory;
    let store = crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);
    let profile = hub.config.read().await.harnesses[harness].clone();
    hub.probe_one(harness, &profile).await.unwrap();
    let catalog = hub.models_catalog().await;
    catalog["harnesses"]
        .as_array()
        .into_iter()
        .flatten()
        .find(|h| h["harness"] == harness)
        .and_then(|h| h["models"].as_array().cloned())
        .unwrap_or_default()
}

fn strings(v: &Value) -> Vec<String> {
    v.as_array().into_iter().flatten().filter_map(|x| x.as_str().map(str::to_owned)).collect()
}

/// Every difference between what `harness` advertised and what the catalog serves.
async fn parity_gaps(harness: &str) -> Vec<String> {
    let path = fixtures_dir().join(format!("{harness}.json"));
    let fx: Value = serde_json::from_str(&std::fs::read_to_string(&path).unwrap()).unwrap();
    let family = fx["family"].as_str().unwrap();
    let models = served(harness, &path, family).await;
    let expected = fx["expected"].as_array().unwrap();
    let mut gaps = Vec::new();
    for want in expected {
        let id = want["id"].as_str().unwrap();
        if let Some((base, level)) = folded_variant(id, expected) {
            // Antigravity lists `claude-opus-5-5-low` .. `-high` in `availableModels` beside the one
            // `claude-opus-5-5` its model option offers: the catalog serves the model once, with the
            // level as one of its efforts (`model_catalog::variant_efforts`), picked through its
            // effort option.
            let base_row = models.iter().find(|m| m["id"] == base);
            if !base_row.is_some_and(|m| strings(&m["efforts"]).iter().any(|l| l == level)) {
                gaps.push(format!(
                    "{harness}: {id} folds into {base}, which does not serve {level}"
                ));
            }
            continue;
        }
        let Some(got) = models.iter().find(|m| m["id"] == id) else {
            gaps.push(format!("{harness}: {id} is not served"));
            continue;
        };
        let levels = strings(&want["levels"]);
        let shown = strings(&got["efforts"]);
        // One level is no choice: the picker draws no column for it either way.
        if levels.len() > 1 && shown != levels {
            gaps.push(format!("{harness}: {id} levels {levels:?}, served {shown:?}"));
        }
        if levels.len() <= 1 && shown.len() > 1 {
            gaps.push(format!("{harness}: {id} has no levels, served {shown:?}"));
        }
        if want["speed"] == json!(true) && got["fast"] != json!(true) {
            gaps.push(format!("{harness}: {id} has Speed, served fast={}", got["fast"]));
        }
    }
    gaps
}

/// `<base>-<level>` where the harness also lists `base` and `level` is one of `base`'s levels: one
/// id per level of a model the catalog serves once.
fn folded_variant<'a>(id: &'a str, expected: &'a [Value]) -> Option<(&'a str, &'a str)> {
    let (base, level) = id.rsplit_once('-')?;
    let base_entry = expected.iter().find(|e| e["id"] == base)?;
    strings(&base_entry["levels"]).iter().any(|l| l == level).then_some((base, level))
}

macro_rules! parity {
    ($($name:ident => $harness:literal),* $(,)?) => {$(
        #[cfg(unix)]
        #[tokio::test]
        async fn $name() {
            let gaps = parity_gaps($harness).await;
            assert!(gaps.is_empty(), "{} gap(s):\n{}", gaps.len(), gaps.join("\n"));
        }
    )*};
}

parity! {
    grok_serves_every_model_with_its_levels_and_speed => "grok",
    pi_serves_every_model_with_its_levels => "pi",
    muse_serves_every_model_with_its_levels => "muse",
    antigravity_serves_every_model_with_its_levels => "antigravity",
    prime_serves_every_model_with_its_levels => "prime",
    opencode_serves_every_model_with_its_levels => "opencode",
}
