use super::{ProviderAuth, codex_home, from_config, has_word, provider_auth, wrapper_route};
use std::collections::BTreeMap;

fn auth(config: &str, env: &[(&str, &str)]) -> ProviderAuth {
    let env = env.iter().map(|(k, v)| (k.to_string(), v.to_string())).collect();
    from_config(&config.parse().expect("test config"), &env)
}

fn configured(a: &ProviderAuth) -> bool {
    matches!(a, ProviderAuth::Configured(_))
}

#[test]
fn default_and_openai_use_the_openai_sign_in() {
    assert_eq!(auth("", &[]), ProviderAuth::OpenAiLogin);
    assert_eq!(auth("model = \"gpt-5\"\n", &[]), ProviderAuth::OpenAiLogin);
    assert_eq!(auth("model_provider = \"openai\"\n", &[]), ProviderAuth::OpenAiLogin);
    // A same-named table cannot replace Codex's own provider.
    let shadow = "model_provider = \"openai\"\n[model_providers.openai]\nexperimental_bearer_token = \"t\"\n";
    assert_eq!(auth(shadow, &[]), ProviderAuth::OpenAiLogin);
}

/// The sr layout on the capture minis (hq#2569 #2): a custom provider with
/// a bearer token. `codex login status` says "Not logged in" there.
#[test]
fn a_custom_provider_with_a_bearer_token_is_configured() {
    let config = "model_provider = \"subrouter\"\n[model_providers.subrouter]\nname = \"Subrouter\"\nbase_url = \"http://127.0.0.1:31415/v1\"\nexperimental_bearer_token = \"secret\"\nwire_api = \"responses\"\n";
    let a = auth(config, &[]);
    assert!(configured(&a), "{a:?}");
    let ProviderAuth::Configured(detail) = a else { unreachable!() };
    assert!(detail.contains("subrouter") && !detail.contains("secret"), "{detail}");
    // An empty token is no token.
    let empty = "model_provider = \"x\"\n[model_providers.x]\nexperimental_bearer_token = \" \"\nenv_key = \"X_KEY\"\n";
    assert!(matches!(auth(empty, &[]), ProviderAuth::Missing(_)));
}

#[test]
fn an_env_key_counts_only_when_set() {
    let config = "model_provider = \"router\"\n[model_providers.router]\nbase_url = \"https://r.example/v1\"\nenv_key = \"ROUTER_KEY\"\n";
    assert!(configured(&auth(config, &[("ROUTER_KEY", "k")])));
    assert!(matches!(auth(config, &[]), ProviderAuth::Missing(_)));
    assert!(matches!(auth(config, &[("ROUTER_KEY", "  ")]), ProviderAuth::Missing(_)));
}

#[test]
fn an_auth_command_or_no_credential_is_configured() {
    let command = "model_provider = \"c\"\n[model_providers.c]\nbase_url = \"https://c/v1\"\n[model_providers.c.auth]\ncommand = \"print-token\"\n";
    assert!(configured(&auth(command, &[])));
    let open = "model_provider = \"proxy\"\n[model_providers.proxy]\nbase_url = \"http://127.0.0.1:8080/v1\"\n";
    assert!(configured(&auth(open, &[])));
    for local in ["oss", "ollama", "lmstudio"] {
        assert!(configured(&auth(&format!("model_provider = \"{local}\"\n"), &[])), "{local}");
    }
}

#[test]
fn requires_openai_auth_defers_to_the_sign_in() {
    let config = "model_provider = \"azure\"\n[model_providers.azure]\nbase_url = \"https://a/v1\"\nrequires_openai_auth = true\nexperimental_bearer_token = \"t\"\n";
    assert_eq!(auth(config, &[]), ProviderAuth::OpenAiLogin);
}

#[test]
fn the_active_profile_picks_the_provider() {
    let config = "profile = \"sr\"\nmodel_provider = \"openai\"\n[profiles.sr]\nmodel_provider = \"subrouter\"\n[model_providers.subrouter]\nexperimental_bearer_token = \"t\"\n";
    assert!(configured(&auth(config, &[])));
    // A profile without its own provider keeps the top level's.
    let plain = "profile = \"fast\"\nmodel_provider = \"subrouter\"\n[profiles.fast]\nmodel = \"o3\"\n[model_providers.subrouter]\nexperimental_bearer_token = \"t\"\n";
    assert!(configured(&auth(plain, &[])));
    let back = "profile = \"plain\"\nmodel_provider = \"subrouter\"\n[profiles.plain]\nmodel_provider = \"openai\"\n";
    assert_eq!(auth(back, &[]), ProviderAuth::OpenAiLogin);
}

#[test]
fn an_undefined_provider_is_missing() {
    assert!(matches!(auth("model_provider = \"nope\"\n", &[]), ProviderAuth::Missing(_)));
}

/// `CODEX_HOME` names the config read; a missing or broken config is
/// the OpenAI sign-in's case.
#[test]
fn codex_home_selects_the_config() {
    let dir = std::env::temp_dir().join(format!("amx-codex-provider-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    let env: BTreeMap<String, String> =
        BTreeMap::from([("CODEX_HOME".into(), dir.display().to_string())]);
    assert_eq!(codex_home(&env), Some(dir.clone()));
    assert_eq!(provider_auth(&env), ProviderAuth::OpenAiLogin);
    std::fs::write(dir.join("config.toml"), "not toml [").unwrap();
    assert_eq!(provider_auth(&env), ProviderAuth::OpenAiLogin);
    std::fs::write(
        dir.join("config.toml"),
        "model_provider = \"sr\"\n[model_providers.sr]\nexperimental_bearer_token = \"t\"\n",
    )
    .unwrap();
    assert!(matches!(provider_auth(&env), ProviderAuth::Configured(_)));
    let home: BTreeMap<String, String> = BTreeMap::from([("HOME".into(), "/u".into())]);
    assert_eq!(codex_home(&home), Some(std::path::PathBuf::from("/u/.codex")));
    let _ = std::fs::remove_dir_all(dir);
}

/// A fresh folder for one wrapper test.
fn wrapper_dir(name: &str) -> std::path::PathBuf {
    let dir = std::env::temp_dir().join(format!(
        "amx-codex-wrapper-{name}-{}-{}",
        std::process::id(),
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos()
    ));
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

/// The cmux-codex wrapper's shape (`~/.local/bin/codex` -> cmux-codex): no `auth.json`, every
/// run through `sr2 codex`. It is a working route, not a missing sign-in (cmux#79890).
const SR2_WRAPPER: &str = r#"#!/bin/sh
# cmux-codex -> Subrouter2. Routes every invocation through `sr2 codex`.
real="${CMUX_CODEX_REAL_BIN:-$HOME/.local/libexec/cmux-codex/cmux-codex}"
sr=""
for candidate in "$HOME/.local/bin/sr2" "$(command -v sr2 2>/dev/null)"; do
  if [ -n "$candidate" ] && [ -x "$candidate" ]; then sr="$candidate"; break; fi
done
if [ -z "$sr" ]; then exec "$real" "$@"; fi
exec "$sr" codex "$@"
"#;

#[cfg(unix)]
#[test]
fn an_sr2_wrapper_on_path_is_a_working_route() {
    let dir = wrapper_dir("sr2");
    let wrapper = dir.join("cmux-codex");
    std::fs::write(&wrapper, SR2_WRAPPER).unwrap();
    let codex = dir.join("codex");
    std::os::unix::fs::symlink(&wrapper, &codex).unwrap();

    let route = wrapper_route(&codex, |bin| bin == "sr2").expect("the sr2 wrapper routes Codex");
    assert!(route.contains("sr2") && route.contains("`codex`"), "{route}");
    // Without sr2 the wrapper runs Codex unrouted: the ChatGPT sign-in decides again.
    assert_eq!(wrapper_route(&codex, |_| false), None);

    let _ = std::fs::remove_dir_all(dir);
}

#[test]
fn a_wrapper_setting_model_provider_is_a_working_route() {
    let dir = wrapper_dir("provider");
    let codex = dir.join("codex");
    std::fs::write(
        &codex,
        "#!/bin/sh\nexec /opt/codex/bin/codex -c model_provider=router \"$@\"\n",
    )
    .unwrap();
    let route = wrapper_route(&codex, |_| false).expect("a model_provider override routes Codex");
    assert!(route.contains("model_provider"), "{route}");
    let _ = std::fs::remove_dir_all(dir);
}

#[test]
fn codex_itself_and_comment_only_mentions_are_no_route() {
    let dir = wrapper_dir("plain");
    // A native binary (no `#!`), and npm's node launcher, are Codex itself.
    let native = dir.join("codex");
    std::fs::write(&native, b"\xcf\xfa\xed\xfe sr2 model_provider").unwrap();
    assert_eq!(wrapper_route(&native, |_| true), None);
    let npm = dir.join("codex.js");
    std::fs::write(&npm, "#!/usr/bin/env node\nimport('./bin/codex.js');\n").unwrap();
    assert_eq!(wrapper_route(&npm, |_| true), None);
    // A router or provider named only in a comment runs nothing.
    let commented = dir.join("commented");
    std::fs::write(
        &commented,
        "#!/bin/sh\n# once ran sr2 with model_provider\nexec codex \"$@\"\n",
    )
    .unwrap();
    assert_eq!(wrapper_route(&commented, |_| true), None);
    assert_eq!(wrapper_route(&dir.join("missing"), |_| true), None);
    let _ = std::fs::remove_dir_all(dir);
}

#[test]
fn a_gateway_launcher_is_a_route_by_its_name() {
    for program in ["/usr/local/bin/sr2", "subrouter2"] {
        let route = wrapper_route(std::path::Path::new(program), |_| false);
        assert!(route.is_some_and(|r| r.contains("gateway")), "{program}");
    }
}

#[test]
fn a_router_name_counts_only_as_a_whole_word() {
    assert!(has_word("exec \"$HOME/.local/bin/sr2\" codex", "sr2"));
    assert!(has_word("sr2 codex", "sr2"));
    assert!(has_word("-c model_provider=x", "model_provider"));
    assert!(!has_word("csr2 codex", "sr2"));
    assert!(!has_word("sr2x codex", "sr2"));
    assert!(!has_word("my_model_provider_x", "model_provider"));
}
