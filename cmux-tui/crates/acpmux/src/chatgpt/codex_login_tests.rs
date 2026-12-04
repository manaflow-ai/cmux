//! Codex's own Sign in with ChatGPT (`codex_login`) against the fake OAuth server of `tests.rs`.

use std::collections::HashMap;

use serde_json::Value;

use super::oauth::{challenge, form_encode};
use super::tests::{ACCOUNT, Setup, query, setup};
use super::{Endpoints, store};

/// Codex's own Sign in with ChatGPT (`codex_login`, the port of `codex login`'s browser login):
/// against the fake issuer, through the loopback callback to Codex's `auth.json`.
async fn codex_flow(s: &Setup) -> (super::codex_login::Flow, HashMap<String, String>) {
    let endpoints = Endpoints { callback_port: 0, ..Endpoints::at(&s.fake.base) };
    let flow = super::codex_login::Flow::bind(endpoints).await.expect("bind");
    let params = query(&flow.url);
    s.fake.state.lock().unwrap().nonce = params["nonce"].clone();
    (flow, params)
}

/// The browser sign-in writes Codex's own login file: the shape `codex login` persists
/// (codex-rs/login `persist_tokens_async`), owner-only, with no API key minted.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn codex_s_browser_sign_in_writes_codex_s_own_auth_json() {
    let s = setup().await;
    let (flow, params) = codex_flow(&s).await;
    assert_eq!(params["client_id"], super::CODEX_CLIENT_ID);
    assert_eq!(params["code_challenge_method"], "S256");
    assert_eq!(params["codex_cli_simplified_flow"], "true");
    assert_eq!(params["originator"], "codex_cli_rs");
    // `localhost`: a Cloud machine's listener is reached through a tab whose localhost is it.
    let redirect = params["redirect_uri"].clone();
    assert!(redirect.starts_with("http://localhost:") && redirect.ends_with("/auth/callback"));
    let port: u16 =
        redirect["http://localhost:".len()..].trim_end_matches("/auth/callback").parse().unwrap();
    // agent_login's automatic page: this link (on OpenAI's issuer; the fake serves plain http on
    // 127.0.0.1) and that port.
    let on_openai = flow.url.replacen(&s.fake.base, "https://auth.openai.com", 1);
    assert!(on_openai.starts_with("https://auth.openai.com/oauth/authorize?"), "{}", flow.url);
    assert_eq!(crate::agent_login::parse::auto_url(&on_openai), Some((on_openai.clone(), port)));

    let home = s._root.path().join("codex-home");
    let finish = tokio::spawn({
        let home = home.clone();
        async move { flow.finish(&home).await }
    });
    // A stray request and another sign-in's callback leave it waiting.
    let base = format!("http://127.0.0.1:{port}");
    assert_eq!(reqwest::get(format!("{base}/favicon.ico")).await.unwrap().status(), 404);
    let other = reqwest::get(format!("{base}/auth/callback?code=x&state=not-this")).await.unwrap();
    assert_eq!(other.status(), 400);
    assert!(!finish.is_finished());

    let callback = format!(
        "{base}/auth/callback?{}",
        form_encode(&[("code", "c1"), ("state", &params["state"])])
    );
    let page = reqwest::get(&callback).await.unwrap();
    assert_eq!(page.status(), 200);
    let html = page.text().await.unwrap();
    assert!(html.contains("<h1>Signed in with ChatGPT</h1>"), "{html}");
    assert!(html.contains("data-auth-brand=\"cmux-chatgpt\""), "the branded page, not a bare one");
    finish.await.unwrap().expect("signed in");

    let exchange = s.fake.state.lock().unwrap().token_forms[0].clone();
    assert_eq!(exchange["redirect_uri"], redirect);
    assert_eq!(challenge(&exchange["code_verifier"]), params["code_challenge"]);
    let path = home.join("auth.json");
    let auth: Value = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
    assert_eq!(auth["auth_mode"], "chatgpt");
    assert!(auth["OPENAI_API_KEY"].is_null(), "no API key is minted");
    assert_eq!(auth["tokens"]["access_token"], "access-0");
    assert_eq!(auth["tokens"]["refresh_token"], "refresh-0");
    assert_eq!(auth["tokens"]["account_id"], ACCOUNT);
    assert!(auth["tokens"]["id_token"].as_str().is_some_and(|t| t.split('.').count() == 3));
    assert_eq!(auth["tokens"]["oauth_provenance"]["client_id"], super::CODEX_CLIENT_ID);
    assert_eq!(auth["tokens"]["oauth_provenance"]["issuer"], s.fake.base);
    assert!(auth["last_refresh"].as_str().is_some_and(|t| t.ends_with('Z')));
    // What acpmux reads as Codex signed in on this machine.
    assert!(crate::agent_login::signed_in_at(crate::agent_login::Agent::Codex, &home));
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        assert_eq!(std::fs::metadata(&path).unwrap().permissions().mode() & 0o777, 0o600);
    }
    // The daemon's own connection store is untouched: this is Codex's login, not a connection.
    assert!(store::all(&s.places.home).is_empty());
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn codex_s_browser_sign_in_writes_nothing_without_a_chatgpt_plan_or_on_a_denial() {
    let s = setup().await;
    s.fake.state.lock().unwrap().account = None;
    let home = s._root.path().join("codex-home");
    for (extra, code) in
        [(None, "no_chatgpt_account"), (Some(("error", "access_denied")), "access_denied")]
    {
        let (flow, params) = codex_flow(&s).await;
        let redirect = params["redirect_uri"].replace("localhost", "127.0.0.1");
        let finish = tokio::spawn({
            let home = home.clone();
            async move { flow.finish(&home).await }
        });
        let mut pairs = vec![("state", params["state"].as_str())];
        pairs.push(extra.unwrap_or(("code", "c1")));
        let html = reqwest::get(format!("{redirect}?{}", form_encode(&pairs)))
            .await
            .unwrap()
            .text()
            .await
            .unwrap();
        assert!(html.contains("data-auth-state=\"error\"") && html.contains(code), "{html}");
        assert_eq!(finish.await.unwrap().unwrap_err().code, code);
        assert!(!home.join("auth.json").exists());
    }
}

/// `codex login`'s port handoff (codex-rs/login `bind_server`): a later sign-in asks the one on the
/// port to stop (`GET /cancel`) and takes the port; the earlier one ends cancelled.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_later_codex_sign_in_takes_the_port_from_the_earlier_one() {
    let s = setup().await;
    let (first, _) = codex_flow(&s).await;
    let port: u16 = query(&first.url)["redirect_uri"]["http://localhost:".len()..]
        .trim_end_matches("/auth/callback")
        .parse()
        .unwrap();
    let home = s._root.path().join("codex-home");
    let earlier = tokio::spawn({
        let home = home.clone();
        async move { first.finish(&home).await }
    });
    let endpoints = Endpoints { callback_port: port, ..Endpoints::at(&s.fake.base) };
    let second = super::codex_login::Flow::bind(endpoints).await.expect("the port, handed over");
    assert!(query(&second.url)["redirect_uri"].contains(&format!(":{port}/")));
    assert_eq!(earlier.await.unwrap().unwrap_err().code, "cancelled");
}

/// TODO(cmux) holds: the device code login is off unless `CMUX_CODEX_DEVICE_AUTH=1`.
#[test]
fn the_device_code_login_is_off_unless_turned_on() {
    use super::codex_login::device_auth_enabled_by;
    assert!(!device_auth_enabled_by(None));
    assert!(!device_auth_enabled_by(Some("")));
    assert!(!device_auth_enabled_by(Some("0")));
    assert!(!device_auth_enabled_by(Some("true")));
    assert!(device_auth_enabled_by(Some("1")));
}

/// The Codex sign-in page is cmux's (no bare page): the brand row with both marks on their own
/// tiles, light and dark, still self-contained.
#[test]
fn the_codex_sign_in_page_is_branded() {
    use super::oauth::Page;
    let ok = Page::codex_signed_in().html();
    assert!(ok.contains("<h1>Signed in with ChatGPT</h1>"));
    assert!(ok.contains("Codex in cmux now runs on your ChatGPT plan."));
    assert!(ok.contains("class=\"tile cmux\"") && ok.contains("class=\"tile chatgpt\""));
    assert!(
        ok.contains(".tile.chatgpt{background:#000000")
            && ok.contains(".tile.chatgpt{background:#ffffff")
    );
    assert!(!ok.contains("<script") && !ok.contains("@import") && !ok.contains("https://"), "{ok}");
    // Every page of the listener carries it, failures too.
    assert!(Page::failed("access_denied").html().contains("data-auth-brand=\"cmux-chatgpt\""));
}

/// The port keeps its Apache-2.0 license text and attribution beside it.
#[test]
fn the_codex_port_keeps_its_license_and_attribution() {
    let license = include_str!("LICENSE-codex");
    assert!(license.contains("Apache License") && license.contains("Version 2.0, January 2004"));
    for source in [include_str!("codex_login.rs"), include_str!("oauth.rs")] {
        assert!(source.contains("https://github.com/openai/codex"));
        assert!(source.contains("Copyright 2025 OpenAI"));
        assert!(source.contains("Apache License, Version 2.0"));
    }
}
