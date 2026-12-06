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
