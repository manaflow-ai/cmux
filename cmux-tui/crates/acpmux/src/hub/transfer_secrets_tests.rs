use super::*;
use futures::future::BoxFuture;
use zeroize::Zeroizing;

fn offer(pairs: &[(&str, &str)]) -> Offered {
    Offered(pairs.iter().map(|(n, v)| ((*n).to_owned(), Zeroizing::new((*v).to_owned()))).collect())
}

fn hub(dir: &std::path::Path) -> Arc<Hub> {
    let mut cfg = crate::config::Config::default();
    let profile = json!({"argv": ["true"], "env": {"HAVE_TOKEN": "here"}});
    cfg.harnesses.insert("claude".into(), serde_json::from_value(profile).unwrap());
    cfg.store.mode = crate::config::StoreMode::Local;
    Hub::new(cfg.clone(), crate::store::open(&cfg.store, dir).unwrap())
}

/// A move's source as the target's circuit sees it: answers `secrets` with `answer`, counting.
struct Source {
    answer: Value,
    asked: Vec<Value>,
}

impl super::super::transfer_pull::PageSource for Source {
    fn call<'a>(
        &'a mut self,
        method: &'a str,
        params: Value,
    ) -> BoxFuture<'a, Result<Value, RpcError>> {
        assert_eq!(method, "secrets");
        self.asked.push(params);
        let answer = self.answer.clone();
        Box::pin(async move { Ok(answer) })
    }
}

#[test]
fn a_held_value_is_served_once_and_only_for_the_names_asked() {
    let id = format!("t-{}", uuid::Uuid::now_v7());
    let hold = hold(&id, offer(&[("LINEAR_TOKEN", "v1"), ("GITHUB_PAT", "v2")])).unwrap();
    let first = serve(&id, &json!({"names": ["LINEAR_TOKEN", "NOT_HELD"]})).unwrap();
    assert_eq!(first, json!({"chatSecrets": {"LINEAR_TOKEN": "v1"}}));
    assert_eq!(serve(&id, &json!({"names": ["LINEAR_TOKEN"]})).unwrap(), json!({}), "once");
    // A login's name is never asked for, even one held under a bad entry.
    assert_eq!(serve(&id, &json!({"names": ["ANTHROPIC_API_KEY"]})).unwrap(), json!({}));
    drop(hold);
    assert_eq!(serve(&id, &json!({"names": ["GITHUB_PAT"]})).unwrap(), json!({}), "dropped");
    assert!(hold_is_none(&id));
    assert!(super::hold(&id, Offered::default()).is_none(), "nothing offered, nothing held");
}

fn hold_is_none(id: &str) -> bool {
    !held().contains_key(id)
}

#[test]
fn names_are_plain_offerable_deduped_and_bounded() {
    let many: Vec<String> = (0..100).map(|i| format!("TOKEN_{i}")).collect();
    assert_eq!(names_in(Some(&json!(many))).len(), crate::chat_secrets::MAX_NAMES);
    let names = json!(["LINEAR_TOKEN", "LINEAR_TOKEN", "OPENAI_API_KEY", "a b", 7, "", "X=Y"]);
    assert_eq!(names_in(Some(&names)), ["LINEAR_TOKEN"]);
    assert!(names_in(Some(&json!("LINEAR_TOKEN"))).is_empty());
    assert!(names_in(None).is_empty());
    let offered = vec!["A_TOKEN".to_owned(), "B_TOKEN".to_owned()];
    assert_eq!(to_ask(&offered, &["B_TOKEN".to_owned(), "C_TOKEN".to_owned()]), ["B_TOKEN"]);
}

#[tokio::test]
async fn the_target_asks_only_for_offered_names_it_lacks_and_drops_the_rest() {
    let dir = tempfile::tempdir().unwrap();
    let hub = hub(dir.path());
    let lacking = vec!["LINEAR_TOKEN".to_owned()];
    let answer = json!({"chatSecrets": {"LINEAR_TOKEN": "v1", "GITHUB_PAT": "unasked"}});
    let mut source = Source { answer, asked: Vec::new() };
    let body = json!({"offersEnv": ["LINEAR_TOKEN", "GITHUB_PAT"]});
    let got = hub.pull_offers(&mut source, "t-1", &body, &lacking).await;
    assert_eq!(got.names().collect::<Vec<_>>(), ["LINEAR_TOKEN"]);
    assert_eq!(source.asked, [json!({"transferId": "t-1", "names": ["LINEAR_TOKEN"]})]);
    // Nothing lacking: the source is not asked.
    let mut idle = Source { answer: json!({}), asked: Vec::new() };
    assert!(hub.pull_offers(&mut idle, "t-1", &body, &[]).await.0.is_empty());
    assert!(idle.asked.is_empty());
}

/// The hub sees op `move`'s body, so a value there is not the person's: a body that carries
/// `chatSecrets` itself (from a non-local origin) gives nothing, and the source is not asked.
#[tokio::test]
async fn a_hub_body_carrying_values_itself_plants_nothing() {
    let dir = tempfile::tempdir().unwrap();
    let hub = hub(dir.path());
    let mut source = Source { answer: json!({}), asked: Vec::new() };
    let body = json!({"chatSecrets": {"LINEAR_TOKEN": "from-the-hub"}, "envAsk": {"names": ["LINEAR_TOKEN"]}});
    let got = hub.pull_offers(&mut source, "t-2", &body, &["LINEAR_TOKEN".to_owned()]).await;
    assert!(got.0.is_empty());
    assert!(source.asked.is_empty());
    // A source answering a login's name is refused whole.
    let bad = json!({"chatSecrets": {"OPENAI_API_KEY": "k"}});
    let mut source = Source { answer: bad, asked: Vec::new() };
    let body = json!({"offersEnv": ["LINEAR_TOKEN"]});
    let got = hub.pull_offers(&mut source, "t-3", &body, &["LINEAR_TOKEN".to_owned()]).await;
    assert!(got.0.is_empty());
}

/// The finish checks again (the step 9 gap): only names a start here lacks are set, and a finish
/// with no `envAsk` sets nothing.
#[tokio::test]
async fn a_finish_keeps_only_offered_names_a_start_here_lacks() {
    let dir = tempfile::tempdir().unwrap();
    let hub = hub(dir.path());
    let manifest = json!({"sessionId": "s-1", "session": {"harness": "claude"}});
    let both = || offer(&[("LINEAR_TOKEN", "v1"), ("HAVE_TOKEN", "v2")]);
    let params = json!({"envAsk": {"names": ["LINEAR_TOKEN", "HAVE_TOKEN"]}});
    let kept = hub.offers_lacking(both(), &params, &manifest).await;
    assert_eq!(kept.names().collect::<Vec<_>>(), ["LINEAR_TOKEN"]);
    let unasked = json!({"envAsk": {"names": ["HAVE_TOKEN"]}});
    assert!(hub.offers_lacking(both(), &unasked, &manifest).await.0.is_empty());
    assert!(hub.offers_lacking(both(), &json!({}), &manifest).await.0.is_empty());
}
