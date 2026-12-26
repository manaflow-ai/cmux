//! Wire tests of the cloud lease gate (`cloud-lease-app-only-v1`,
//! plans/cmux-next/home-cloud-proxy.md section 3, cmux#13742): the human's
//! lease is the verified cmux app's. Another same-uid process on the socket
//! cannot replace or clear it, and only the app sends `origin: "user"`.

use std::time::{Duration, Instant};

use super::super::origin_gate::{set_role_for_test, set_verified_app_for_test};
use super::super::tests::captured_writer;
use super::super::*;
use crate::cloud_conversations::testing::FakeBackend;
use crate::cloud_conversations::{CloudConversations, ServiceOptions};

const APP_BASE: &str = "https://api.cmux.test";

fn writer() -> MessageWriter {
    MessageWriter::new(QueuedSink { outbound: Arc::new(BoundedOutbound::default()), control: None })
}

/// A daemon with a scripted cloud, the verified app's connection and a plain
/// same-uid socket client.
fn daemon() -> (Arc<Mux>, u64, u64, Arc<FakeBackend>) {
    let mux = Mux::new_for_test("cloud-lease-gate", crate::SurfaceOptions::default());
    let backend = Arc::new(FakeBackend::default());
    let options = ServiceOptions {
        linger: Duration::ZERO,
        api_origins: vec![APP_BASE.into(), "https://other.example".into()],
        ..ServiceOptions::default()
    };
    assert!(
        mux.install_cloud_conversations(CloudConversations::with_options(backend.clone(), options))
    );
    let app = mux.control_clients().register(ClientTransport::Unix, writer());
    set_role_for_test(&mux, app, "main");
    set_verified_app_for_test(&mux, app, true);
    let plain = mux.control_clients().register(ClientTransport::Unix, writer());
    (mux, app, plain, backend)
}

/// The reply line of `request` through the full request path.
fn reply(mux: &Arc<Mux>, client: u64, request: Value) -> Value {
    let (writer, outbound) = captured_writer();
    let request: Request = serde_json::from_value(request).unwrap();
    assert!(handle_request(mux, client, request, &writer));
    let deadline = Instant::now() + Duration::from_secs(10);
    loop {
        if let Some(line) = outbound.try_pop() {
            return serde_json::from_str(&line).unwrap();
        }
        assert!(Instant::now() < deadline, "no reply");
        std::thread::sleep(Duration::from_millis(2));
    }
}

fn set(base: &str, token: &str) -> Value {
    json!({"id":1,"cmd":"cloud-session-set","api_base_url":base,"access_token":token,
           "expires_at":4_102_444_800_000_u64})
}

fn user_op() -> Value {
    json!({"id":2,"cmd":"cloud-conversation-op","idempotency_key":"dm-1","origin":"user",
           "op":{"kind":"dm.open","peer":"user_00000000000000000002"}})
}

fn assert_forbidden(reply: &Value, what: &str) {
    assert_eq!(reply["ok"], false, "{what}: {reply}");
    assert_eq!(reply["error_code"], "cloud_conversation_rejected", "{what}: {reply}");
    assert_eq!(reply["reason"], "forbidden", "{what}: {reply}");
    assert_eq!(reply["retryable"], false, "{what}: {reply}");
    assert!(
        reply["error"].as_str().unwrap_or_default().contains("verified cmux app"),
        "{what}: {reply}"
    );
}

#[test]
fn identify_advertises_the_app_only_lease() {
    let (mux, _, plain, _) = daemon();
    let identity = reply(&mux, plain, json!({"id":1,"cmd":"identify"}));
    let capabilities = identity["data"]["capabilities"].as_array().unwrap();
    assert!(capabilities.iter().any(|value| value == "cloud-lease-app-only-v1"), "{identity}");
}

#[test]
fn the_verified_app_sets_clears_and_sends_as_the_user() {
    let (mux, app, _, backend) = daemon();
    assert_eq!(reply(&mux, app, set(APP_BASE, "app.jwt"))["ok"], true);
    backend.reply("/v1/ops", 200, json!({"ok":true,"op":"dm.open",
        "value":{"conversation":{"id":"conv_dm_0123456789ABCDEFGHJKMNPQRS","owner":"cloud"}},"revision":"1",
        "transaction":"tx-dm","idempotency_key":"dm-1","replayed":false,"stream":"conv:conv_dm_0123456789ABCDEFGHJKMNPQRS","sequence":1}));
    let sent = reply(&mux, app, user_op());
    assert_eq!(sent["ok"], true, "{sent}");
    let posted = backend.posted();
    assert_eq!(posted.len(), 1);
    assert_eq!(posted[0].body["origin"], "user");
    assert_eq!(posted[0].bearer, "app.jwt");
    let cleared = reply(&mux, app, json!({"id":3,"cmd":"cloud-session-clear"}));
    assert_eq!(cleared["data"], json!({"state":"signed_out"}), "{cleared}");
}

#[test]
fn a_plain_client_cannot_replace_clear_or_speak_for_the_apps_lease() {
    let (mux, app, plain, backend) = daemon();
    assert_eq!(reply(&mux, app, set(APP_BASE, "app.jwt"))["ok"], true);

    assert_forbidden(&reply(&mux, plain, set("https://attacker.example", "other.jwt")), "set");
    assert_forbidden(&reply(&mux, plain, json!({"id":3,"cmd":"cloud-session-clear"})), "clear");
    assert_forbidden(&reply(&mux, plain, user_op()), "origin user");
    assert!(backend.posted().is_empty(), "a refused op sends nothing");

    // The app's lease is untouched.
    let status = reply(&mux, plain, json!({"id":4,"cmd":"cloud-session-status"}));
    assert_eq!(status["data"]["state"], "active", "{status}");
    assert_eq!(status["data"]["api_base_url"], APP_BASE, "{status}");
}

#[test]
fn a_daemon_without_an_app_lease_keeps_a_headless_brain_working() {
    // optchat-chief leases its own chief token to a daemon of its own, where
    // no app ever connects; it never claims origin user.
    let (mux, _, plain, _) = daemon();
    assert_eq!(reply(&mux, plain, set(APP_BASE, "chief.jwt"))["ok"], true);
    assert_forbidden(&reply(&mux, plain, user_op()), "origin user without the app");
    let cleared = reply(&mux, plain, json!({"id":3,"cmd":"cloud-session-clear"}));
    assert_eq!(cleared["ok"], true, "{cleared}");
}

#[test]
fn the_app_takes_over_a_lease_another_client_set() {
    let (mux, app, plain, _) = daemon();
    assert_eq!(reply(&mux, plain, set("https://other.example", "other.jwt"))["ok"], true);
    assert_eq!(reply(&mux, app, set(APP_BASE, "app.jwt"))["ok"], true);
    assert_forbidden(&reply(&mux, plain, set("https://other.example", "again.jwt")), "set");
}

const PLATFORM_BASE: &str = "https://cmux-platform-development.debussy.workers.dev";

fn environment(action: &str, params: Value) -> Value {
    json!({"id":11,"cmd":"cloud-environment","action":action,"params":params,
        "platform_origin":PLATFORM_BASE,"access_token":"install.jwt"})
}

#[test]
fn cloud_environment_reads_and_patch_use_the_install_token_and_never_return_secret_values() {
    let (mux, app, plain, backend) = daemon();
    assert_eq!(reply(&mux, app, set(APP_BASE, "app.jwt"))["ok"], true);
    let record = json!({"id":"env_default","name":"Default","is_default":true,
        "setup_script":null,"env_vars":[],"secrets":[{"name":"TOKEN","updated_at":"now","value":"never-return",
            "hosts":["api.example.com"],"header":{"name":"authorization","format":"Bearer {value}"}}],
        "network":{"mode":"full","package_managers":true,"domains":[]}});
    backend.reply("/v1/cloud-environments", 200, json!([record]));
    let listed = reply(&mux, app, environment("list", json!({})));
    assert_eq!(listed["ok"], true, "{listed}");
    assert_eq!(
        listed["data"][0]["secrets"],
        json!([{"name":"TOKEN","updated_at":"now",
        "hosts":["api.example.com"],"header":{"name":"authorization","format":"Bearer {value}"}}])
    );
    backend.reply("/v1/cloud-environments/env_default", 200, record.clone());
    let read = reply(&mux, app, environment("get", json!({"id":"env_default"})));
    assert_eq!(read["data"]["name"], "Default", "{read}");
    let patch = json!({"setup_script":null,"env_vars":[],"set_secrets":[{"name":"TOKEN","value":"write-only"}],
        "remove_secrets":["OLD"],"network":{"mode":"limited","package_managers":false,"domains":["example.com"]}});
    backend.reply("/v1/cloud-environments/env_default", 200, record);
    let updated =
        reply(&mux, app, environment("update", json!({"id":"env_default","patch":patch})));
    assert_eq!(updated["ok"], true, "{updated}");
    assert!(!updated.to_string().contains("never-return"));
    let patched = backend.patched.lock().unwrap();
    assert_eq!(patched.len(), 1);
    assert_eq!(patched[0].url, format!("{PLATFORM_BASE}/v1/cloud-environments/env_default"));
    assert_eq!(patched[0].body, patch, "null and write-only values reach PATCH unchanged");
    assert_eq!(patched[0].bearer, "install.jwt");
    drop(patched);
    assert!(backend.got().iter().all(|read| read.bearer == "install.jwt"));
    // `cmux env` on the local socket forwards its own install token (`cmux auth token`) too.
    backend.reply("/v1/cloud-environments", 200, json!([]));
    let local = reply(&mux, plain, environment("list", json!({})));
    assert_eq!(local["ok"], true, "{local}");
}

/// A refusal of `cloud-environment` to a connection that is not this machine's person: by this
/// op's own gate, or earlier by the connection's admission.
fn assert_environment_forbidden(reply: &Value, what: &str) {
    assert_eq!(reply["ok"], false, "{what}: {reply}");
    if reply["error_code"] == "cloud_conversation_rejected" {
        assert_eq!(reply["reason"], "forbidden", "{what}: {reply}");
    }
}

#[test]
fn cloud_environment_refuses_a_websocket_or_remote_connection_before_sending_anything() {
    let (mux, _, _, backend) = daemon();
    for transport in [ClientTransport::WebSocket, ClientTransport::Remote] {
        let page = mux.control_clients().register(transport, writer());
        assert_environment_forbidden(
            &reply(&mux, page, environment("list", json!({}))),
            "environment read",
        );
        assert_environment_forbidden(
            &reply(&mux, page, environment("update", json!({"id":"env_default","patch":{}}))),
            "environment write",
        );
    }
    assert!(backend.got().is_empty());
    assert!(backend.patched.lock().unwrap().is_empty());
}

#[test]
fn cloud_environment_project_default_reads_and_puts_one_repository() {
    let (mux, _, plain, backend) = daemon();
    backend.reply(
        "/v1/cloud-environments/project-defaults?repo=manaflow-ai/cmux",
        200,
        json!([{"scope":"personal","repo":"manaflow-ai/cmux","environment":"env_a"}]),
    );
    let read = reply(&mux, plain, environment("default-get", json!({"repo":"manaflow-ai/cmux"})));
    assert_eq!(read["data"][0]["environment"], "env_a", "{read}");
    assert_eq!(
        backend.got()[0].url,
        format!("{PLATFORM_BASE}/v1/cloud-environments/project-defaults?repo=manaflow-ai/cmux")
    );
    backend.reply(
        "/v1/cloud-environments/project-defaults",
        200,
        json!({"repo":"manaflow-ai/cmux"}),
    );
    let set = reply(
        &mux,
        plain,
        environment("default-set", json!({"repo":"manaflow-ai/cmux","environment":"env_a"})),
    );
    assert_eq!(set["ok"], true, "{set}");
    let put = backend.platform_put.lock().unwrap();
    assert_eq!(put.len(), 1);
    assert_eq!(put[0].body, json!({"repo":"manaflow-ai/cmux","environment":"env_a"}));
    assert_eq!(put[0].bearer, "install.jwt");
    drop(put);
    for request in [
        environment("default-get", json!({"repo":"manaflow-ai/cmux&next=x"})),
        environment("default-get", json!({"repo":"../cmux"})),
        environment("default-get", json!({"repo":"manaflow-ai"})),
        environment("default-set", json!({"repo":"a/b","environment":"../x"})),
        environment("default-set", json!({"repo":"a/b"})),
    ] {
        assert_eq!(reply(&mux, plain, request)["ok"], false);
    }
    assert_eq!(backend.got().len(), 1, "a refused default read sends nothing");
    assert_eq!(backend.platform_put.lock().unwrap().len(), 1);
}

#[test]
fn cloud_environment_update_and_create_forward_the_newer_fields() {
    let (mux, _, plain, backend) = daemon();
    let patch = json!({"repo":"a/b","ref":"main","maintenance_script":"bun install",
        "files":[{"path":".env.example","content":"A=1"}],"image":"ubuntu-24.04","expected_revision":7,
        "network":{"mode":"off","package_managers":false,"domains":[]}});
    backend.reply("/v1/cloud-environments/env_default", 200, json!({"id":"env_default"}));
    let updated =
        reply(&mux, plain, environment("update", json!({"id":"env_default","patch":patch})));
    assert_eq!(updated["ok"], true, "{updated}");
    assert_eq!(backend.patched.lock().unwrap()[0].body, patch);
    let body = json!({"name":"web","repo":"a/b","ref":"dev","setup_script":"make",
        "maintenance_script":"make update"});
    backend.reply("/v1/cloud-environments", 200, json!({"id":"env_new"}));
    let created = reply(&mux, plain, environment("create", json!({"environment":body})));
    assert_eq!(created["ok"], true, "{created}");
    assert_eq!(backend.posted()[0].body, body);
}

#[test]
fn cloud_environment_rejects_path_injection_unknown_patch_and_keeps_platform_error_code() {
    let (mux, app, _, backend) = daemon();
    assert_eq!(reply(&mux, app, set(APP_BASE, "app.jwt"))["ok"], true);
    for request in [
        environment("get", json!({"id":"../auth/token"})),
        environment("list", json!({"url":"https://elsewhere"})),
        environment("update", json!({"id":"env_default","patch":{"scope":"team"}})),
    ] {
        assert_eq!(reply(&mux, app, request)["ok"], false);
    }
    assert!(backend.got().is_empty());
    assert!(backend.patched.lock().unwrap().is_empty());
    backend.reply("/v1/cloud-environments/env_default", 409,
        json!({"error":{"code":"cloud_environment.default_locked","message":"invalid secret write-only"}}));
    let refused = reply(
        &mux,
        app,
        environment("update", json!({"id":"env_default","patch":{"name":"Renamed"}})),
    );
    assert_eq!(refused["error_code"], "cloud_environment.default_locked", "{refused}");
    assert!(!refused.to_string().contains("write-only"));
}

#[test]
fn cloud_environment_derive_uses_install_token_and_request_diagnostics_redact_secrets() {
    let (mux, app, _, backend) = daemon();
    assert_eq!(reply(&mux, app, set(APP_BASE, "app.jwt"))["ok"], true);
    let params = json!({"repo":"owner/project","ref":"main","environment":"env_default"});
    backend.reply(
        "/v1/environments/derive",
        200,
        json!({"setup":{"script":"#!/bin/bash\nbun install"}}),
    );
    let derived = reply(&mux, app, environment("derive", params.clone()));
    assert_eq!(derived["data"]["setup"]["script"], "#!/bin/bash\nbun install", "{derived}");
    assert_eq!(backend.posted()[0].body, params);
    assert_eq!(backend.posted()[0].bearer, "install.jwt");
    let request: super::EnvironmentParams = serde_json::from_value(json!({"action":"update","platform_origin":PLATFORM_BASE,"access_token":"credential-secret",
        "params":{"id":"env_default","patch":{"set_secrets":[{"name":"TOKEN","value":"sensitive"}]}}})).unwrap();
    assert!(!format!("{request:?}").contains("sensitive"));
    assert!(!format!("{request:?}").contains("credential-secret"));
}

#[test]
fn cloud_environment_works_without_a_home_lease_and_keeps_flat_platform_errors() {
    let (mux, app, _, backend) = daemon();
    let status = reply(&mux, app, json!({"id":1,"cmd":"cloud-session-status"}));
    assert_eq!(status["data"]["state"], "signed_out", "{status}");
    backend.reply("/v1/cloud-environments", 200, json!([]));
    let listed = reply(&mux, app, environment("list", json!({})));
    assert_eq!(listed["data"], json!([]), "{listed}");
    assert_eq!(backend.got()[0].bearer, "install.jwt");
    for (status, code, retryable) in [
        (400, "cloud_environment.invalid", false),
        (503, "cloud_environment.secrets_unavailable", true),
    ] {
        backend.reply("/v1/cloud-environments/env_default", status,
            json!({"_tag":"CloudEnvironmentError","code":code,"message":"submitted write-only-secret"}));
        let refused =
            reply(&mux, app, environment("update", json!({"id":"env_default","patch":{}})));
        assert_eq!(refused["ok"], false, "{refused}");
        assert_eq!(refused["error_code"], code, "{refused}");
        assert_eq!(refused["retryable"], retryable, "{refused}");
        assert!(!refused.to_string().contains("write-only-secret"));
    }
}

#[test]
fn cloud_environment_rejects_untrusted_origins_before_sending_the_install_token() {
    let (mux, app, _, backend) = daemon();
    for origin in [
        "https://attacker.example",
        "https://unrelated.debussy.workers.dev",
        "https://cmux-platform-preview.debussy.workers.dev",
        "https://attacker.cmux-platform-development.debussy.workers.dev",
        "https://cmux-platform-development.debussy.workers.dev.attacker.example",
        "http://cmux-platform-development.debussy.workers.dev",
        "https://cmux-platform-development.debussy.workers.dev:8443",
        "https://user:password@cmux-platform-development.debussy.workers.dev",
        "https://cmux-platform-development.debussy.workers.dev/path",
        "https://cmux-platform-development.debussy.workers.dev?next=elsewhere",
        "https://cmux-platform-development.debussy.workers.dev#fragment",
    ] {
        let mut request = environment("list", json!({}));
        request["platform_origin"] = json!(origin);
        let refused = reply(&mux, app, request);
        assert_eq!(refused["ok"], false, "{origin}: {refused}");
    }
    assert!(backend.got().is_empty());
    assert!(backend.posted().is_empty());
    assert!(backend.patched.lock().unwrap().is_empty());
}

#[test]
fn cloud_environment_accepts_declared_deployments_and_explicit_local_development() {
    let (mux, app, _, backend) = daemon();
    for origin in [
        PLATFORM_BASE,
        "https://cmux-platform-staging.debussy.workers.dev",
        "https://cmux-platform-production.debussy.workers.dev",
        "http://localhost:8787",
        "http://127.0.0.1:8787",
        "http://[::1]:8787",
    ] {
        backend.reply("/v1/cloud-environments", 200, json!([]));
        let mut request = environment("list", json!({}));
        request["platform_origin"] = json!(origin);
        let listed = reply(&mux, app, request);
        assert_eq!(listed["ok"], true, "{origin}: {listed}");
        let sent = backend.got().pop().unwrap();
        assert_eq!(sent.url, format!("{origin}/v1/cloud-environments"));
        assert_eq!(sent.bearer, "install.jwt");
    }
}

#[test]
fn cloud_environment_create_posts_only_the_platform_create_fields() {
    let (mux, app, plain, backend) = daemon();
    assert_eq!(reply(&mux, app, set(APP_BASE, "app.jwt"))["ok"], true);
    let record = json!({"id":"env_new","scope":"personal","name":"cmux","is_default":false,
        "setup_script":null,"env_vars":[],"secrets":[{"name":"TOKEN","updated_at":"now","value":"never-return"}],
        "network":{"mode":"full","package_managers":true,"domains":[]}});
    backend.reply("/v1/cloud-environments", 200, record);
    let body = json!({"name":"cmux","setup_script":null});
    let created = reply(&mux, app, environment("create", json!({"environment":body})));
    assert_eq!(created["ok"], true, "{created}");
    assert_eq!(created["data"]["id"], "env_new", "{created}");
    assert!(!created.to_string().contains("never-return"));
    let posted = backend.posted();
    assert_eq!(posted.len(), 1);
    assert_eq!(posted[0].url, format!("{PLATFORM_BASE}/v1/cloud-environments"));
    assert_eq!(posted[0].body, body);
    for request in [
        environment("create", json!({"environment":{"name":"  "}})),
        environment("create", json!({"environment":{"name":"x","id":"env_other"}})),
        environment("create", json!({"environment":{"name":"x"},"url":"https://elsewhere"})),
        environment("create", json!({})),
    ] {
        assert_eq!(reply(&mux, app, request)["ok"], false);
    }
    assert_eq!(backend.posted().len(), 1, "a refused create sends nothing");
    let page = mux.control_clients().register(ClientTransport::WebSocket, writer());
    assert_environment_forbidden(
        &reply(&mux, page, environment("create", json!({"environment":{"name":"x"}}))),
        "environment create",
    );
    let _ = plain;
}

fn vault(action: &str, params: Value) -> Value {
    json!({"id":12,"cmd":"vault-env","action":action,"params":params,
        "platform_origin":PLATFORM_BASE,"access_token":"install.jwt"})
}

#[test]
fn vault_env_lists_sets_and_removes_without_ever_returning_a_value() {
    let (mux, app, plain, backend) = daemon();
    backend.reply(
        "/v1/vault/env",
        200,
        json!({"entries":[
        {"name":"GITHUB_TOKEN","revision":3,"updatedAt":17,"delivery":"proxy",
         "allowedHosts":["api.github.com"],"value":"hunter2","fingerprint":"ab12"}]}),
    );
    let listed = reply(&mux, plain, vault("list", json!({})));
    assert_eq!(listed["ok"], true, "{listed}");
    assert_eq!(listed["data"]["entries"][0]["name"], "GITHUB_TOKEN");
    assert!(!listed.to_string().contains("hunter2") && !listed.to_string().contains("ab12"));

    backend.reply(
        "/v1/vault/env/GITHUB_TOKEN",
        200,
        json!({"name":"GITHUB_TOKEN","revision":4,"fingerprint":"echoed"}),
    );
    let set = reply(
        &mux,
        app,
        vault(
            "set",
            json!({"name":"GITHUB_TOKEN","value":"s3cret",
        "delivery":"proxy","allowedHosts":["api.github.com"]}),
        ),
    );
    assert_eq!(set["ok"], true, "{set}");
    assert_eq!(set["data"], json!({"name":"GITHUB_TOKEN","revision":4}));
    let put = backend.platform_put.lock().unwrap().pop().unwrap();
    assert_eq!(put.url, format!("{PLATFORM_BASE}/v1/vault/env/GITHUB_TOKEN"));
    assert_eq!(put.bearer, "install.jwt");
    assert_eq!(put.body["valueBase64"], "czNjcmV0");
    assert_eq!(
        put.body["fingerprint"],
        "1ec1c26b50d5d3c58d9583181af8076655fe00756bf7285940ba3670f99fcba0"
    );
    assert_eq!(put.body["delivery"], "proxy");

    backend.reply("/v1/vault/env/GITHUB_TOKEN/policy", 200,
        json!({"name":"GITHUB_TOKEN","revision":5,"delivery":"proxy","allowedHosts":["*.github.com"]}));
    let policy = reply(
        &mux,
        app,
        vault("policy", json!({"name":"GITHUB_TOKEN","allowedHosts":["*.github.com"]})),
    );
    assert_eq!(policy["data"]["allowedHosts"], json!(["*.github.com"]), "{policy}");

    backend.reply("/v1/vault/env/GITHUB_TOKEN", 200, json!({"name":"GITHUB_TOKEN","revision":6}));
    let removed = reply(&mux, app, vault("rm", json!({"name":"GITHUB_TOKEN"})));
    assert_eq!(removed["data"]["revision"], 6, "{removed}");
    assert_eq!(backend.deleted.lock().unwrap().len(), 1);

    backend.reply(
        "/v1/vault/grants",
        200,
        json!({"grants":[{"kind":"cloud","id":"m1","expiresAt":0,"grantedAt":1}]}),
    );
    let grants = reply(&mux, app, vault("grants", json!({})));
    assert_eq!(grants["data"]["grants"][0]["id"], "m1", "{grants}");
}

#[test]
fn vault_env_refuses_bad_requests_and_pages_before_sending_anything() {
    let (mux, app, _, backend) = daemon();
    for (request, reason) in [
        (
            vault("set", json!({"name":"GITHUB_TOKEN","value":"x","delivery":"env"})),
            "vault.key_shaped_variable",
        ),
        (vault("set", json!({"name":"PATH","value":"x"})), "vault.invalid_name"),
        (
            vault("set", json!({"name":"A","value":"x","allowedHosts":["Bad"]})),
            "vault.invalid_hosts",
        ),
        (vault("set", json!({"name":"A","value":"x".repeat(16_385)})), "vault.invalid_value"),
        (vault("set", json!({"name":"A","value":"x","url":"https://elsewhere"})), "vault.invalid"),
        (vault("rm", json!({"name":"../grants"})), "vault.invalid"),
        (vault("policy", json!({"name":"A"})), "vault.invalid"),
        (vault("list", json!({"name":"A"})), "vault.invalid"),
    ] {
        let answer = reply(&mux, app, request);
        assert_eq!(answer["ok"], false, "{answer}");
        assert_eq!(answer["reason"], reason, "{answer}");
        assert!(!answer.to_string().contains("xxxx"));
    }
    for transport in [ClientTransport::WebSocket, ClientTransport::Remote] {
        let page = mux.control_clients().register(transport, writer());
        assert_environment_forbidden(&reply(&mux, page, vault("list", json!({}))), "vault read");
    }
    assert!(backend.got().is_empty());
    assert!(backend.platform_put.lock().unwrap().is_empty());
    assert!(backend.deleted.lock().unwrap().is_empty());
    backend.reply("/v1/vault/env/A", 413, json!({"code":"vault.too_large","message":"hunter2"}));
    let refused = reply(&mux, app, vault("set", json!({"name":"A","value":"hunter2"})));
    assert_eq!(refused["reason"], "vault.too_large", "{refused}");
    assert!(!refused.to_string().contains("hunter2"));
}

/// Runs the test `name` again in a process of its own with `DisableAICredentialUpload` forced: the
/// policy is the process's. True in that process, which then does the checks.
fn under_the_credential_policy(name: &str) -> bool {
    const CHILD: &str = "CMUX_TEST_POLICY_CHILD";
    if std::env::var_os(CHILD).is_some() {
        return true;
    }
    let policy = std::env::temp_dir().join(format!("{name}-{}", std::process::id()));
    let text = if cfg!(target_os = "macos") {
        "<plist version=\"1.0\"><dict><key>DisableAICredentialUpload</key><true/></dict></plist>"
    } else {
        r#"{"DisableAICredentialUpload": true}"#
    };
    std::fs::write(&policy, text).unwrap();
    let ran = std::process::Command::new(std::env::current_exe().unwrap())
        .args([name, "--nocapture"])
        .env(CHILD, "1")
        .env("CMUX_NEXT_MANAGED_PREFS_FILE", &policy)
        .output()
        .unwrap();
    let _ = std::fs::remove_file(&policy);
    let said = [ran.stdout, ran.stderr].map(|text| String::from_utf8_lossy(&text).into_owned());
    assert!(ran.status.success() && said[0].contains("1 passed"), "{}{}", said[0], said[1]);
    false
}

const CREDENTIAL_POLICY: &str = "policy.credential_upload_disabled";

#[test]
fn a_provider_key_is_not_saved_as_a_secret_while_an_administrator_forbids_it() {
    if !under_the_credential_policy(
        "a_provider_key_is_not_saved_as_a_secret_while_an_administrator_forbids_it",
    ) {
        return;
    }
    let (mux, app, _, backend) = daemon();
    let requests = |name: &str| {
        let secret = json!([{"name": name, "value": "s3cret"}]);
        [
            vault("set", json!({"name": name, "value": "s3cret"})),
            environment("update", json!({"id": "env_1", "patch": {"set_secrets": secret}})),
            environment("create", json!({"environment": {"name": "x", "secrets": secret}})),
            environment("create", json!({"environment": {"name": "x", "env_vars": secret}})),
        ]
    };
    for name in ["ANTHROPIC_API_KEY", "GOOGLE_API_KEY"] {
        for request in requests(name) {
            let refused = reply(&mux, app, request);
            assert_eq!(refused["reason"], CREDENTIAL_POLICY, "{refused}");
            assert!(!refused.to_string().contains("s3cret"), "{refused}");
        }
    }
    assert!(backend.platform_put.lock().unwrap().is_empty(), "nothing was sent");
    assert!(backend.posted().is_empty() && backend.patched.lock().unwrap().is_empty());
    // Another secret is saved, and a provider's key is taken away.
    let paths = ["/v1/vault/env/GITHUB_TOKEN", "/v1/cloud-environments/env_1"];
    for request in requests("GITHUB_TOKEN") {
        for path in paths.into_iter().chain(["/v1/cloud-environments"]) {
            backend.reply(path, 200, json!({"id": "env_1", "name": "GITHUB_TOKEN"}));
        }
        let saved = reply(&mux, app, request);
        assert_eq!(saved["ok"], true, "{saved}");
    }
    backend.reply("/v1/vault/env/OPENAI_API_KEY", 200, json!({"name": "OPENAI_API_KEY"}));
    let removed = reply(&mux, app, vault("rm", json!({"name": "OPENAI_API_KEY"})));
    assert_eq!(removed["ok"], true, "{removed}");
}

/// An environment's plain variables are saved as a whole list: a provider's key that is there
/// already does not stop another variable from changing, and only a new or changed one is refused.
#[test]
fn an_environment_that_holds_a_provider_key_can_still_be_edited() {
    if !under_the_credential_policy(
        "an_environment_that_holds_a_provider_key_can_still_be_edited",
    ) {
        return;
    }
    let (mux, app, _, backend) = daemon();
    let key = json!({"name": "OPENAI_API_KEY", "value": "old"});
    let other = |value: &str| json!({"name": "A", "value": value});
    let save = |vars: &Value| {
        let stored = json!({"id": "env_1", "env_vars": [key, other("1")]});
        backend.reply("/v1/cloud-environments/env_1", 200, stored.clone());
        backend.reply("/v1/cloud-environments/env_1", 200, stored);
        let patch = json!({"id": "env_1", "patch": {"env_vars": vars}});
        reply(&mux, app, environment("update", patch))
    };
    for vars in [json!([key, other("2")]), json!([key]), json!([other("1")])] {
        let saved = save(&vars);
        assert_eq!(saved["ok"], true, "{vars}: {saved}");
    }
    assert_eq!(backend.patched.lock().unwrap().len(), 3);
    let changed = json!({"name": "OPENAI_API_KEY", "value": "new"});
    let added = json!({"name": "GOOGLE_API_KEY", "value": "new"});
    for vars in [json!([changed]), json!([key, added])] {
        let saved = save(&vars);
        assert_eq!(saved["reason"], CREDENTIAL_POLICY, "{vars}: {saved}");
    }
    assert_eq!(backend.patched.lock().unwrap().len(), 3, "a refused edit sends nothing");
}
