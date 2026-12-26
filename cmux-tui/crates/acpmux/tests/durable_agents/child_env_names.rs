//! Which names of the daemon's environment its children see. Every value is made up.

use super::*;

const NAMES: &str = include_str!("env_names.txt");

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn which_names_a_child_sees() {
    let names: Vec<&str> = NAMES.lines().filter_map(|l| l.split_once(' ')).map(|x| x.1).collect();
    let env: Vec<(&str, &str)> = names.iter().map(|n| (*n, "made-up")).collect();
    let mut daemon = Daemon::with_env("envnames", "approve-all", &env);
    daemon.sigterm();
    let told = daemon.home.join("told");
    let families = ["other", "claude", "codex", "gemini", "grok", "opencode"];
    let mut harnesses = serde_json::Map::new();
    for f in families {
        let mut h = json!({"argv": ["python3", FAKE]});
        if f != "other" {
            h["family"] = json!(f);
        }
        harnesses.insert(format!("h-{f}"), h);
    }
    std::fs::write(
        daemon.home.join("config.json"),
        json!({"harnesses": harnesses, "defaultHarness": "h-other", "permissionPolicy": "ask",
            "notifyCommand": format!("env | cut -d= -f1 > {}", told.display()),
            "notify_command": format!("env | cut -d= -f1 > {}", told.display())})
        .to_string(),
    )
    .unwrap();
    daemon.start();
    for f in families {
        let mut rpc = daemon.rpc().await;
        let made = rpc
            .reply(
                "session/new",
                json!({"cwd": daemon.home, "mcpServers": [],
                "_meta": {"acpmux": {"harness": format!("h-{f}")}}}),
            )
            .await;
        let Some(session) = made["result"]["sessionId"].as_str().map(str::to_owned) else {
            eprintln!("NOSTART {f} {}", made["error"]);
            continue;
        };
        rpc.call(
            "session/prompt",
            json!({"sessionId": session,
            "prompt": [{"type": "text", "text": format!("envs: {}", names.join(","))}]}),
        )
        .await;
        let deadline = Instant::now() + Duration::from_secs(20);
        let seen = loop {
            let found = daemon.events(&session).iter().find_map(|e| {
                let text = e["msg"]["params"]["update"]["content"]["text"].as_str()?;
                serde_json::from_str::<serde_json::Map<String, Value>>(text).ok()
            });
            if let Some(found) = found {
                break found;
            }
            assert!(Instant::now() < deadline, "{f}: no answer");
            tokio::time::sleep(Duration::from_millis(50)).await;
        };
        for (name, value) in seen {
            if value != "" {
                eprintln!("SEEN agent:{f} {name}");
            }
        }
    }
    let session = new_session(&daemon).await;
    let mut rpc = daemon.rpc().await;
    let _ = rpc
        .send(
            "session/prompt",
            json!({"sessionId": session,
            "prompt": [{"type": "text", "text": "ask: go"}]}),
        )
        .await;
    let deadline = Instant::now() + Duration::from_secs(20);
    while !told.exists() && Instant::now() < deadline {
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    tokio::time::sleep(Duration::from_millis(300)).await;
    match std::fs::read_to_string(&told) {
        Ok(text) => {
            for line in text.lines().filter(|l| names.contains(l)) {
                eprintln!("SEEN notify {line}");
            }
        }
        Err(_) => eprintln!("NOSTART notify"),
    }
    eprintln!("PROBED {} names", names.len());
}
