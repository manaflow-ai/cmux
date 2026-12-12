use cmuxd::{DaemonConfig, DaemonServer};
use cmuxd_cli::args::{CliAction, parse_args};
use cmuxd_cli::run_invocation;
use serde_json::Value;
use tokio::sync::watch;

fn s(items: &[&str]) -> Vec<String> {
    items.iter().map(|v| (*v).to_string()).collect()
}

#[test]
fn cli_arg_parser_maps_domains_without_clap() {
    let inv = parse_args(&s(&["--json", "workspace", "create", "alpha", "/tmp"])).unwrap();
    assert!(inv.json_output);
    assert!(
        matches!(inv.action, CliAction::Rpc { ref method, .. } if method == "workspace.create")
    );

    let inv = parse_args(&s(&["list-workspaces"])).unwrap();
    assert!(matches!(inv.action, CliAction::Rpc { ref method, .. } if method == "workspace.list"));

    let inv = parse_args(&s(&["acp", "start", "mock", "bot"])).unwrap();
    assert!(matches!(inv.action, CliAction::Rpc { ref method, .. } if method == "agent.start"));

    let inv = parse_args(&s(&["bench", "--iters", "50"])).unwrap();
    assert_eq!(inv.action, CliAction::Bench { iters: 50 });
}

#[tokio::test]
async fn cli_live_dispatch_and_bench_against_cmuxd() {
    let sock = std::env::temp_dir().join(format!(
        "cmuxd_cli_live_{}_{}.sock",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    ));
    let server = DaemonServer::bind(DaemonConfig {
        socket_path: sock.clone(),
        state_dir: None,
        ..DaemonConfig::default()
    })
    .unwrap();
    let sock_str = server.socket_path().display().to_string();
    let (tx, rx) = watch::channel(false);
    let srv = tokio::spawn(async move { server.run_until_shutdown(rx).await });

    let out = run_invocation(parse_args(&s(&["--socket", &sock_str, "--json", "ping"])).unwrap())
        .await
        .unwrap();
    let v: Value = serde_json::from_str(&out).unwrap();
    assert_eq!(v["pong"], true);

    let out = run_invocation(
        parse_args(&s(&[
            "--socket",
            &sock_str,
            "--json",
            "new-workspace",
            "demo",
            "/tmp",
        ]))
        .unwrap(),
    )
    .await
    .unwrap();
    let ws: Value = serde_json::from_str(&out).unwrap();
    assert_eq!(ws["title"], "demo");

    let bench_out = run_invocation(
        parse_args(&s(&[
            "--socket", &sock_str, "--json", "bench", "--iters", "25",
        ]))
        .unwrap(),
    )
    .await
    .unwrap();
    let b: Value = serde_json::from_str(&bench_out).unwrap();
    assert_eq!(b["iters"], 25);

    let _ = tx.send(true);
    srv.await.unwrap().unwrap();
}

#[tokio::test]
async fn cli_keygen_remote_noise_rpc_and_resume() {
    use cmuxd::noise_server::NoiseServerConfig;
    use cmuxd_net::{PeerAuthStore, StaticKeypair};

    let dir = std::env::temp_dir().join(format!(
        "cmuxd_cli_noise_{}_{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    ));
    std::fs::create_dir_all(&dir).unwrap();
    let client_key_path = dir.join("client.key");
    let client_key_str = client_key_path.display().to_string();

    let kg_out =
        run_invocation(parse_args(&s(&["--json", "keygen", "--out", &client_key_str])).unwrap())
            .await
            .unwrap();
    let kg: Value = serde_json::from_str(&kg_out).unwrap();
    let client_pub = kg["public_key"].as_str().unwrap();

    let server_key = StaticKeypair::load_or_create(&dir.join("server.key")).unwrap();
    let server_pub = server_key.public_b64();
    let mut auth = PeerAuthStore::new();
    auth.allow_peer(
        StaticKeypair::decode_public_b64(client_pub).unwrap(),
        "cli-test",
    );

    let server = DaemonServer::bind(DaemonConfig {
        socket_path: dir.join("cmuxd.sock"),
        state_dir: None,
        noise: Some(NoiseServerConfig {
            listen_addr: "127.0.0.1:0".into(),
            keypair: server_key,
            auth,
        }),
        ..DaemonConfig::default()
    })
    .unwrap();
    let (tx, rx) = watch::channel(false);
    let (addr_tx, addr_rx) = tokio::sync::oneshot::channel();
    let srv = tokio::spawn(async move {
        server
            .run_until_shutdown_with_noise_notify(rx, Some(addr_tx))
            .await
    });
    let addr_str = addr_rx.await.unwrap().to_string();

    let ws_out = run_invocation(
        parse_args(&s(&[
            "--remote",
            &addr_str,
            "--noise-key",
            &client_key_str,
            "--server-pub",
            &server_pub,
            "--json",
            "new-workspace",
            "RemoteCLI",
            "/tmp",
        ]))
        .unwrap(),
    )
    .await
    .unwrap();
    let ws: Value = serde_json::from_str(&ws_out).unwrap();
    assert_eq!(ws["title"], "RemoteCLI");

    let res_out = run_invocation(
        parse_args(&s(&[
            "--remote",
            &addr_str,
            "--noise-key",
            &client_key_str,
            "--server-pub",
            &server_pub,
            "--json",
            "resume",
            "--after-seq",
            "0",
        ]))
        .unwrap(),
    )
    .await
    .unwrap();
    let res: Value = serde_json::from_str(&res_out).unwrap();
    assert!(res["count"].as_u64().unwrap() >= 1);
    assert_eq!(res["last_seen"], res["head_seq"]);

    let _ = tx.send(true);
    srv.await.unwrap().unwrap();
    let _ = std::fs::remove_dir_all(&dir);
}
