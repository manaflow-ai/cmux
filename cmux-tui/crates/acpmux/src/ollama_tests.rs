use super::*;

/// `/api/tags` as Ollama 0.40.26 answers it: a tool-calling model, an embedding one, and a pulled
/// cloud model.
fn tags() -> Value {
    json!({"models": [
        {"name": "qwen3:0.6b", "details": {"context_length": 40960},
         "capabilities": ["completion", "tools", "thinking"]},
        {"name": "nomic-embed-text:latest", "capabilities": ["embedding"]},
        {"name": "glm-5.4:cloud", "remote_host": "https://ollama.com:443",
         "capabilities": ["completion", "tools", "vision"]},
    ]})
}

/// A server on loopback that answers `GET /api/tags` with [`tags`] and `POST /api/me` with
/// `status`.
fn server(status: &'static str) -> String {
    use std::io::{Read as _, Write as _};
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let base = format!("http://{}", listener.local_addr().unwrap());
    std::thread::spawn(move || {
        for stream in listener.incoming() {
            let mut stream = stream.unwrap();
            let mut request = [0u8; 4096];
            let read = stream.read(&mut request).unwrap();
            let request = String::from_utf8_lossy(&request[..read]).into_owned();
            let (status, body) = if request.starts_with("GET /api/tags ") {
                ("200 OK", tags().to_string())
            } else if request.starts_with("POST /api/me ") {
                (status, "{}".to_owned())
            } else {
                ("404 Not Found", "{}".to_owned())
            };
            let _ = write!(
                stream,
                "HTTP/1.1 {status}\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{body}",
                body.len()
            );
        }
    });
    base
}

fn env(pairs: &[(&str, &str)]) -> BTreeMap<String, String> {
    pairs.iter().map(|(k, v)| ((*k).to_owned(), (*v).to_owned())).collect()
}

fn names(survey: &Survey) -> Vec<&str> {
    survey.models.iter().map(|m| m.name.as_str()).collect()
}

#[test]
fn ollama_host_is_read_as_ollama_reads_it() {
    for (host, base) in [
        (None, "http://127.0.0.1:11434"),
        (Some(" "), "http://127.0.0.1:11434"),
        (Some("0.0.0.0"), "http://127.0.0.1:11434"),
        (Some("0.0.0.0:8080"), "http://127.0.0.1:8080"),
        (Some(":8080"), "http://127.0.0.1:8080"),
        (Some("::1"), "http://[::1]:11434"),
        (Some("[::]:8080"), "http://127.0.0.1:8080"),
        (Some("gpu.lan"), "http://gpu.lan:11434"),
        (Some("https://gpu.example/ollama/"), "https://gpu.example/ollama"),
        (Some("http://gpu.example"), "http://gpu.example"),
    ] {
        assert_eq!(server_base(host), base, "{host:?}");
    }
}

/// Signed out, only what runs on this machine is offered; the harness is ready with no account
/// and never reads signed out.
#[tokio::test]
async fn a_signed_out_server_offers_its_local_models() {
    let base = server("401 Unauthorized");
    let found = survey(&env(&[("OLLAMA_HOST", &base)]), true).await;
    assert_eq!((found.running, found.signed_in), (true, Some(false)));
    assert_eq!(names(&found), ["qwen3:0.6b"]);
    assert!(found.ready());
    assert_eq!(auth_of(&found).0, Auth::Unknown);
}

#[tokio::test]
async fn a_signed_in_server_offers_its_cloud_models_too() {
    let base = server("200 OK");
    let found = survey(&env(&[("OLLAMA_HOST", &base)]), false).await;
    assert_eq!(names(&found), ["qwen3:0.6b", "glm-5.4:cloud"]);
    assert_eq!(auth_of(&found).0, Auth::SignedIn);
}

/// The health check calls this from inside a runtime.
#[tokio::test]
async fn the_check_answers_from_inside_a_runtime() {
    let base = server("200 OK");
    assert_eq!(auth(&env(&[("OLLAMA_HOST", &base)])).unwrap().0, Auth::SignedIn);
}

/// No server: a key alone still works. With neither, the harness never reads signed out: that
/// refuses Send, and the chat is what starts Ollama.
#[tokio::test]
async fn with_no_server_only_a_key_is_ready() {
    let closed = {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        format!("http://{}", listener.local_addr().unwrap())
    };
    let key = survey(&env(&[("OLLAMA_HOST", &closed), ("OLLAMA_API_KEY", "k")]), false).await;
    assert!(!key.running && key.ready());
    assert_eq!(auth_of(&key).0, Auth::SignedIn);
    let none = survey(&env(&[("OLLAMA_HOST", &closed)]), false).await;
    assert!(!none.ready());
    let (auth, detail) = auth_of(&none);
    assert_eq!(auth, Auth::Unknown);
    assert!(!crate::harness_health::names_sign_in(&detail.unwrap()));
}

/// A running server with nothing to run owes a sign-in or a pull.
#[test]
fn a_running_server_with_no_usable_model_is_signed_out() {
    let empty = Survey { running: true, signed_in: Some(false), ..Survey::default() };
    let (auth, detail) = auth_of(&empty);
    assert_eq!(auth, Auth::SignedOut);
    assert!(detail.unwrap().contains(LOGIN));
}

/// The server a chat starts is no child of it: ending the chat ended the Ollama every other chat
/// was using (the host ends its harness's descendants, and every process with its mark).
#[cfg(unix)]
#[test]
fn a_started_server_is_not_the_chats_process() {
    use std::os::unix::fs::PermissionsExt as _;
    let dir = tempfile::tempdir().unwrap();
    let program = dir.path().join("ollama");
    std::fs::write(&program, "#!/bin/sh\nexec sleep 60\n").unwrap();
    std::fs::set_permissions(&program, std::fs::Permissions::from_mode(0o755)).unwrap();
    let server = serve_detached(&program).unwrap();
    let ours = crate::agent_host::tree::descendants(&[std::process::id()]);
    let alive = cmux_process::pid::alive(server);
    // SAFETY: the process this test started.
    unsafe { libc::kill(i32::try_from(server).unwrap(), libc::SIGKILL) };
    assert!(alive, "it outlives the shell that started it");
    assert!(!ours.iter().any(|p| p.pid == server), "it is no descendant of the chat");
}

/// The server serves every chat and outlives the one that started it: that chat's secrets and
/// marks never stay in it.
#[cfg(unix)]
#[test]
fn a_started_server_gets_only_what_ollama_reads() {
    for key in
        ["PATH", "HOME", "OLLAMA_HOST", "OLLAMA_MODELS", "https_proxy", "CUDA_VISIBLE_DEVICES"]
    {
        assert!(server_gets(key), "{key}");
    }
    for key in [
        "ACPMUX_HOST_NONCE",
        "ACPMUX_SESSION_TOKEN",
        "OPENCODE_CONFIG_CONTENT",
        "OLLAMA_API_KEY",
        "GITHUB_TOKEN",
        "OPENAI_API_KEY",
        PROBE_ENV,
    ] {
        assert!(!server_gets(key), "{key}");
    }
}

/// OpenCode reads its inline config as JSONC; read as JSON, a comment in it stopped every chat.
#[test]
fn a_commented_config_still_starts_a_chat() {
    let theirs = "{ // mine\n  \"theme\": \"a // b\",\n}";
    let config = opencode_config(Some(theirs), &Survey::default()).unwrap();
    let config: Value = serde_json::from_str(&config).unwrap();
    assert_eq!(config["theme"], "a // b");
    assert_eq!(config["enabled_providers"], json!(["ollama", "ollama-cloud"]));
}

#[test]
fn cloud_models_take_the_local_servers_names() {
    assert_eq!(cloud_name("glm-5.4"), "glm-5.4:cloud");
    assert_eq!(cloud_name("gpt-oss:20b"), "gpt-oss:20b-cloud");
}

/// OpenCode gets Ollama's models and keeps the chat's approval rules.
#[test]
fn the_config_names_only_ollama_and_keeps_the_approvals() {
    let survey = Survey {
        base: "http://127.0.0.1:11434".into(),
        running: true,
        models: usable_models(&tags()),
        ..Survey::default()
    };
    let asking = crate::opencode_ask::asking_config(None);
    let config: Value =
        serde_json::from_str(&opencode_config(asking.as_deref(), &survey).unwrap()).unwrap();
    assert_eq!(config["permission"], json!({"*": "ask"}));
    assert_eq!(config["enabled_providers"], json!(["ollama", "ollama-cloud"]));
    assert_eq!(config["model"], "ollama/qwen3:0.6b");
    let provider = &config["provider"]["ollama"];
    assert_eq!(provider["options"]["baseURL"], "http://127.0.0.1:11434/v1");
    assert_eq!(
        provider["models"]["qwen3:0.6b"]["limit"],
        json!({"context": 40960, "output": 10240})
    );
    assert!(provider["models"].get("nomic-embed-text:latest").is_none());
}
