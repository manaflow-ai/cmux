use std::collections::BTreeSet;
use std::path::PathBuf;

use super::{ir_text, registry};

fn spec_path() -> PathBuf {
    PathBuf::from(crate::manifest_dir()).join("spec/acpmux-protocol.json")
}

/// The committed IR is what the registry emits. To refresh it:
/// `ACPMUX_PROTOCOL_BLESS=1 cargo test -p acpmux protocol_ir_is_current`,
/// then `bun run acpmux-protocol:codegen` in webviews.
#[test]
fn protocol_ir_is_current() {
    let fresh = ir_text();
    let path = spec_path();
    if std::env::var_os("ACPMUX_PROTOCOL_BLESS").is_some() {
        std::fs::create_dir_all(path.parent().unwrap_or(&path)).ok();
        std::fs::write(&path, &fresh).unwrap_or_else(|e| panic!("write {}: {e}", path.display()));
        return;
    }
    let committed = std::fs::read_to_string(&path).unwrap_or_default();
    if committed != fresh {
        // The whole IR, so a run without the tree's write access still yields it.
        eprintln!(
            "----- BEGIN acpmux-protocol.json -----\n{fresh}----- END acpmux-protocol.json -----"
        );
        panic!(
            "{} is stale: rerun with ACPMUX_PROTOCOL_BLESS=1, regenerate the web types, and in the same commit \
             regenerate the phone API contract built from this IR: cd cmux-next-ios/rust && \
             CMUX_UPDATE_PHONE_API=1 cargo test -p cmux-mobile-host --test phone_api_contract",
            path.display()
        );
    }
}

#[test]
fn protocol_registry_names_are_unique() {
    let mut seen = BTreeSet::new();
    for decl in registry() {
        assert!(seen.insert(decl.name), "{} is declared twice", decl.name);
    }
}

#[test]
fn the_pinned_start_is_client_local_and_uses_the_acp_start_shape() {
    let ir = super::ir();
    let methods = ir["methods"].as_array().unwrap();
    let entry = |name: &str| methods.iter().find(|m| m["name"] == name).unwrap();
    let pinned = entry("chat.inference.new");
    assert_eq!(pinned["kind"], "client_local");
    assert_eq!(pinned["params"], entry("session/new")["params"]);
    assert!(pinned.get("result").is_none());
}

#[test]
fn controls_snapshot_is_a_request_and_control_updates_are_notifications() {
    let registry = registry();
    for (name, kind) in [
        (crate::rpc::method::MUX_CONTROLS, super::Kind::Request),
        (crate::rpc::method::MUX_CONTROL, super::Kind::Notification),
    ] {
        assert_eq!(registry.iter().find(|d| d.name == name).unwrap().kind, kind, "{name}");
    }
}

/// Every name the dispatcher and its notifications use is in the registry:
/// the constants in `rpc::method` and the literal names in the server.
#[test]
fn protocol_registry_names_every_served_method() {
    let names: BTreeSet<&str> = registry().iter().map(|d| d.name).collect();
    let module = concat!(
        include_str!("../../../acpmux-rpc/src/rpc/method/mod.rs"),
        "\n",
        include_str!("../../../acpmux-rpc/src/rpc/method/ext.rs"),
    );
    let constant = regex::Regex::new(r#"pub const [A-Z0-9_]+: &str = "([^"]+)";"#).unwrap();
    let literal = regex::Regex::new(r#""((?:_acpmux/|catalog\.|acp\.)[A-Za-z0-9_./]+)""#).unwrap();
    let mut missing = BTreeSet::new();
    for capture in constant.captures_iter(module) {
        if !names.contains(&capture[1]) {
            missing.insert(capture[1].to_owned());
        }
    }
    let sources = [
        include_str!("../server/requests.rs"),
        include_str!("../server/mod.rs"),
        include_str!("../server/chats.rs"),
        include_str!("../server/chat_windows.rs"),
        include_str!("../server/secrets.rs"),
        include_str!("../server/peer_forward.rs"),
        include_str!("../server/remote_guard.rs"),
        include_str!("../server/remote_guard/start_folders.rs"),
        include_str!("../server/remote_guard/web_asking.rs"),
        include_str!("../server/redact.rs"),
        include_str!("../server/requests/composer.rs"),
    ];
    // Prefixes the dispatcher matches on, not method names.
    let prefixes = ["_acpmux/chat", "_acpmux/transfer_"];
    for source in sources {
        // The served code, not the test modules at the end of each file: a test may name a
        // method the server doesn't serve (`request_admission_tests` sends `_acpmux/unknown`).
        let served = source.split("\n#[cfg(test)]\nmod ").next().unwrap_or_default();
        for capture in literal.captures_iter(served) {
            let name = &capture[1];
            if !names.contains(name) && !prefixes.contains(&name) {
                missing.insert(name.to_owned());
            }
        }
    }
    // A dispatcher branch on a constant another module owns (`m == crate::perf_trace::METHOD_SPANS`)
    // names no literal here and no `rpc::method` constant: read the constant from its module, so a
    // method served that way cannot miss the registry (#55624's trace methods did).
    let foreign = regex::Regex::new(r"\bm == crate::((?:[a-z_]+::)+)([A-Z0-9_]+)\b").unwrap();
    let src = PathBuf::from(crate::manifest_dir()).join("src");
    for source in sources {
        let served = source.split("\n#[cfg(test)]\nmod ").next().unwrap_or_default();
        for capture in foreign.captures_iter(served) {
            let module = capture[1].trim_end_matches("::").replace("::", "/");
            if module == "rpc/method" {
                continue;
            }
            let file = [src.join(format!("{module}.rs")), src.join(format!("{module}/mod.rs"))]
                .into_iter()
                .find(|path| path.is_file())
                .unwrap_or_else(|| panic!("no source for crate::{module}"));
            let text = std::fs::read_to_string(&file).unwrap();
            let defined =
                regex::Regex::new(&format!(r#"const {}: &str = "([^"]+)";"#, &capture[2])).unwrap();
            let name = defined
                .captures(&text)
                .unwrap_or_else(|| panic!("{} names no &str in {}", &capture[2], file.display()))
                [1]
            .to_owned();
            if !names.contains(name.as_str()) {
                missing.insert(name);
            }
        }
    }
    assert!(missing.is_empty(), "declare these in protocol::registry(): {missing:?}");
}

/// `_acpmux/sessions` pages (`hub::session_pages`): the IR names its `limit`
/// and `cursor` params and the reply's `nextCursor`, so typed clients may send
/// and read them.
#[test]
fn protocol_sessions_names_its_page_fields() {
    let ir: serde_json::Value = serde_json::from_str(&ir_text()).expect("IR is JSON");
    let fields = |ty: &str| -> BTreeSet<String> {
        ir["types"][ty]["properties"]
            .as_object()
            .map(|props| props.keys().cloned().collect())
            .unwrap_or_default()
    };
    let params = fields("SessionsParams");
    assert!(params.contains("limit") && params.contains("cursor"), "SessionsParams: {params:?}");
    assert!(
        params.contains("localOnly")
            && params.contains("excludeStatus")
            && params.contains("orderBy"),
        "SessionsParams: {params:?}"
    );
    assert!(fields("SessionsResult").contains("nextCursor"), "SessionsResult lacks nextCursor");
}

#[test]
fn protocol_mail_send_supports_optional_reports_target() {
    let ir: serde_json::Value = serde_json::from_str(&ir_text()).expect("IR is JSON");
    let params = &ir["types"]["MailSendParams"];
    let properties = params["properties"].as_object().expect("MailSendParams properties");
    assert_eq!(properties["target"]["type"], serde_json::json!(["string", "null"]));
    assert_eq!(properties["recipient"]["type"], serde_json::json!(["string", "null"]));
    let required = params["required"].as_array().expect("MailSendParams required");
    assert!(required.iter().all(|field| field != "target" && field != "recipient"));
    assert!(required.iter().any(|field| field == "id"));
    assert!(required.iter().any(|field| field == "sender"));
    assert!(required.iter().any(|field| field == "body"));
}

/// Schema and typed forwarding preserve the link guest's owner-approval boundary.
#[test]
fn protocol_author_approval_round_trips() {
    use super::presence::Author;
    use serde_json::{Value, json};
    let guest = json!({"id": "guest:one", "name": "Cy", "approval": "owner"});
    let author: Author = serde_json::from_value(guest.clone()).unwrap();
    assert_eq!(serde_json::to_value(author).unwrap(), guest);
    let person = json!({"id": "user_one", "name": "Cy"});
    let author: Author = serde_json::from_value(person.clone()).unwrap();
    assert_eq!(serde_json::to_value(author).unwrap(), person);
    let invalid = json!({"id": "guest:one", "name": "Cy", "approval": "anyone"});
    assert!(serde_json::from_value::<Author>(invalid).is_err());
    let ir: Value = serde_json::from_str(&ir_text()).unwrap();
    let schema = &ir["types"]["Author"];
    assert_eq!(schema["properties"]["approval"]["anyOf"][0]["$ref"], "#/types/AuthorApproval");
    assert_eq!(ir["types"]["AuthorApproval"]["enum"], json!(["owner"]));
    assert!(!schema["required"].as_array().unwrap().contains(&json!("approval")));
}

/// A keyed method's params are closed, and every request's `_meta.acpmux` names
/// [`super::params::AcpmuxRequestMeta`], so the IR's `types` carries it.
#[test]
fn protocol_keyed_params_are_closed_and_name_the_request_meta() {
    let ir: serde_json::Value = serde_json::from_str(&ir_text()).expect("IR is JSON");
    let agent_hold = &ir["types"]["AgentHoldParams"];
    assert_eq!(agent_hold["additionalProperties"], false, "{agent_hold}");
    assert_eq!(agent_hold["properties"]["_meta"]["$ref"], "#/types/RequestMeta");
    let meta = &ir["types"]["AcpmuxRequestMeta"];
    assert_eq!(meta["additionalProperties"], false, "{meta}");
    let keys: BTreeSet<&str> =
        meta["properties"].as_object().expect("properties").keys().map(String::as_str).collect();
    let listed: BTreeSet<&str> = super::params::ACPMUX_REQUEST_META.iter().copied().collect();
    assert_eq!(keys, listed);
    for key in [
        "localAppToken",
        "personKey",
        crate::prompt_provenance::PERSON_VERIFIED,
        crate::protocol::REQUIRE_ASKING_FIELD,
        crate::protocol::CREATE_KEY_FIELD,
    ] {
        assert!(keys.contains(key), "request metadata lacks {key}");
    }
}

#[test]
fn protocol_claude_login_accepts_an_optional_recovery_session() {
    let ir: serde_json::Value = serde_json::from_str(&ir_text()).unwrap();
    for name in ["AgentLoginStartParams", "AgentLoginFinishParams"] {
        let params = &ir["types"][name];
        assert_eq!(params["additionalProperties"], false);
        assert_eq!(params["properties"]["recoverySession"], true);
        assert!(
            params["required"]
                .as_array()
                .is_none_or(|fields| { !fields.iter().any(|field| field == "recoverySession") })
        );
    }
}

/// Every `_meta.acpmux` key acpmux's own clients put in a request (the CLI, the hand, the TUI, a peer's
/// `initialize`) is one [`super::params::AcpmuxRequestMeta`] lists, so the closed type accepts acpmux's own
/// requests: `acpmux send --class/--thread`, `run --effort/--tag`, a peer's `compression` offer.
#[test]
fn protocol_request_meta_lists_every_key_acpmux_clients_send() {
    let src = PathBuf::from(crate::manifest_dir()).join("src");
    let writes = [
        r#"\b(?:mux|meta)\s*\[\s*"(\w+)"\s*\]\s*="#,
        r#"\b(?:mux|meta)\.set\(\s*"(\w+)""#,
        r#"set_path\(\s*&\["_meta",\s*"acpmux",\s*"(\w+)""#,
    ]
    .map(|pattern| regex::Regex::new(pattern).expect("pattern"));
    let listed: BTreeSet<&str> = super::params::ACPMUX_REQUEST_META.iter().copied().collect();
    let mut files = vec![src.join("client.rs"), src.join("peer.rs"), src.join("prompt_class.rs")];
    // The TUI is its own crate now (acpmux-tui), still one of acpmux's own clients.
    let tui = PathBuf::from(crate::manifest_dir()).join("../acpmux-tui/src");
    let mut dirs = vec![src.join("cli"), src.join("hand"), tui];
    while let Some(dir) = dirs.pop() {
        for entry in std::fs::read_dir(&dir).expect("source dir").flatten() {
            let path = entry.path();
            if path.is_dir() {
                dirs.push(path);
            } else if path.extension().is_some_and(|ext| ext == "rs") {
                files.push(path);
            }
        }
    }
    let mut missing = BTreeSet::new();
    for path in files.iter().filter(|path| !path.to_string_lossy().contains("test")) {
        let text = std::fs::read_to_string(path).expect("source file");
        // A file's own `#[cfg(test)]` module writes test fixtures, not requests.
        let text = text.split("#[cfg(test)]").next().unwrap_or_default();
        for pattern in &writes {
            for key in pattern.captures_iter(text).filter_map(|captures| captures.get(1)) {
                if !listed.contains(key.as_str()) {
                    missing.insert(format!("{}: {}", path.display(), key.as_str()));
                }
            }
        }
    }
    assert!(missing.is_empty(), "add these request keys to ACPMUX_REQUEST_META: {missing:?}");
}

/// acpmux's wire is an ABI (RFD 0178): a change that can break an older or
/// newer peer (a removed method or member, a new required param, a retype, a
/// removed enum value, a result turning nullable) needs a rule in
/// `spec/acpmux-abi.compat.json`. Additive changes are free:
/// `ACPMUX_PROTOCOL_BLESS=1` refreshes `spec/acpmux-abi.surface.json` with the IR.
#[test]
fn abi_is_the_compat_files_newest_revision() {
    let path = PathBuf::from(crate::manifest_dir()).join("spec/acpmux-abi.compat.json");
    let schema = cmux_api_compat::Schema::from_json(&std::fs::read(path).expect("compat file"))
        .expect("compat file parses");
    assert_eq!(super::ABI, schema.current(), "bump protocol::ABI with the compat file's revision");
}

#[test]
fn a_peer_without_abi_reads_as_zero() {
    use serde_json::json;
    assert_eq!(super::peer_abi(&json!({})), 0);
    assert_eq!(super::peer_abi(&json!({"_meta": {"acpmux": {"build": "x"}}})), 0);
    assert_eq!(super::peer_abi(&json!({"_meta": {"acpmux": {"abi": "1"}}})), 0);
    assert_eq!(super::peer_abi(&json!({"_meta": {"acpmux": {"abi": 1}}})), 1);
    assert_eq!(super::peer_abi(&json!({"_meta": {"acpmux": {"abi": u64::MAX}}})), 0);
}

#[test]
fn protocol_abi_breaks_have_rules() {
    let spec = PathBuf::from(crate::manifest_dir()).join("spec");
    let ir: serde_json::Value = serde_json::from_str(&ir_text()).expect("IR is JSON");
    let outcome = cmux_api_compat::json_schema::check_files(
        &ir,
        &spec.join("acpmux-abi.surface.json"),
        &spec.join("acpmux-abi.compat.json"),
        std::env::var_os("ACPMUX_PROTOCOL_BLESS").is_some(),
    )
    .unwrap_or_else(|e| panic!("acpmux ABI check: {e}"));
    assert!(outcome.ok, "{}", outcome.message);
}

#[test]
fn packed_protocol_ir_matches_live_schemars_ir() {
    static PACKED: cmux_embed::PackedStr =
        cmux_embed::packed_str!(include_str!("../../spec/acpmux-protocol.json"));
    assert_eq!(PACKED.inflate(), super::ir_text());
}
