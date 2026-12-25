//! Screenshots are taken by the daemon, independently of the agent's MCP environment.

use super::*;
use std::os::unix::net::UnixListener;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

/// Both hosts have a listening socket. Neither has a page, so Look
/// must ask for a screenshot of the original app's window.
pub(super) async fn check(chief: &mut Rpc, user: &Path, sub: &str, daemon: &Path, control: &Path) {
    let own = cmux_tui_platform::browser_host_socket::for_daemon(daemon);
    let other = user.join("bh-nightly/browser-host.sock");
    let stop = Arc::new(AtomicBool::new(false));
    let watch = |path: &Path| {
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        let listener = UnixListener::bind(path).unwrap();
        listener.set_nonblocking(true).unwrap();
        let stop = stop.clone();
        std::thread::spawn(move || {
            let mut labels = Vec::new();
            while !stop.load(Ordering::Acquire) {
                match listener.accept() {
                    Ok((stream, _)) => {
                        stream.set_read_timeout(Some(Duration::from_secs(2))).unwrap();
                        let mut reader = BufReader::new(stream);
                        let mut line = String::new();
                        if reader.read_line(&mut line).unwrap_or(0) > 0 {
                            let request: Value = serde_json::from_str(&line).unwrap();
                            if request["method"] == "browser.repl.eval" {
                                labels.push(request["params"]["label"].clone());
                            }
                        }
                    }
                    Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                        std::thread::sleep(Duration::from_millis(5));
                    }
                    Err(e) => panic!("capture listener: {e}"),
                }
            }
            labels
        })
    };
    let a = watch(&own);
    let b = watch(&other);
    let log = user.join("window.log");
    for bin in ["agent-tools", "unrelated-bin"] {
        let cli = user.join(bin).join("cmux");
        std::fs::write(
            &cli,
            format!(
                r#"#!/bin/sh
case " $* " in
    *" window screenshot "*) printf '%s %s %s\n' "{bin}" "$1" "$2" >> {} ;;
esac
exit 0
"#,
                daemon_env::sh_quote(log.to_str().unwrap())
            ),
        )
        .unwrap();
    }
    let meta = json!({"harness":"fother","preset":sub,"workspaceId":"d59e99fb-18c2-4588-bd8f-00f4a1261625"});
    let made = chief
        .call("session/new", json!({"cwd":user,"mcpServers":[],"_meta":{"acpmux":meta}}))
        .await;
    let id = made["result"]["sessionId"].as_str().unwrap_or_else(|| panic!("{made}"));
    assert_eq!(
        chief.prompt_text(id, "env: CMUX_CHIEF_OWNER_SOCKET").await,
        format!(
            "CMUX_CHIEF_OWNER_SOCKET={}",
            control.parent().unwrap().parent().unwrap().join("optchat/owner.sock").display()
        )
    );
    let reply = chief.call("_acpmux/turn_frames", json!({"sessionId":id,"look":true})).await;
    stop.store(true, Ordering::Release);
    let labels = a.join().unwrap();
    let foreign = b.join().unwrap();
    let window = std::fs::read_to_string(&log).unwrap_or_default();
    assert!(
        foreign.is_empty()
            && labels.contains(&json!("Turn pictures"))
            && labels.contains(&json!("Turn frames"))
            && window
                .lines()
                .any(|s| s == format!("agent-tools --app-socket {}", control.display()))
            && !window.contains("unrelated-bin"),
        "own {labels:?}, unrelated {foreign:?}, window {window:?}, reply {reply}"
    );
}
