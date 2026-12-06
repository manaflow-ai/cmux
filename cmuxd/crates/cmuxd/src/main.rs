use cmuxd::{DaemonConfig, DaemonServer, default_socket_path};
use std::path::PathBuf;
use tokio::sync::watch;

fn parse_args() -> Result<Option<DaemonConfig>, String> {
    let mut socket_path = default_socket_path();
    let mut state_dir: Option<PathBuf> = None;

    let mut args = std::env::args().skip(1);
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--socket" | "-s" => {
                let val = args.next().ok_or("--socket requires a path")?;
                socket_path = PathBuf::from(val);
            }
            "--state-dir" => {
                let val = args.next().ok_or("--state-dir requires a path")?;
                state_dir = Some(PathBuf::from(val));
            }
            "--version" | "-V" => {
                println!("cmuxd {} (protocol v2)", env!("CARGO_PKG_VERSION"));
                return Ok(None);
            }
            "--help" | "-h" => {
                println!(
                    "cmuxd {} — unified v2 microkernel daemon\n\n\
                     USAGE:\n  cmuxd [--socket <path>] [--state-dir <dir>]\n",
                    env!("CARGO_PKG_VERSION")
                );
                return Ok(None);
            }
            other => return Err(format!("unknown argument `{other}`")),
        }
    }
    Ok(Some(DaemonConfig {
        socket_path,
        state_dir,
    }))
}

#[tokio::main(flavor = "multi_thread", worker_threads = 2)]
async fn main() {
    let cfg = match parse_args() {
        Ok(Some(cfg)) => cfg,
        Ok(None) => return,
        Err(msg) => {
            eprintln!("cmuxd: {msg}");
            std::process::exit(2);
        }
    };

    let server = match DaemonServer::bind(cfg) {
        Ok(s) => s,
        Err(e) => {
            eprintln!("cmuxd: failed to bind: {e}");
            std::process::exit(1);
        }
    };

    eprintln!(
        "cmuxd {} listening on {}",
        env!("CARGO_PKG_VERSION"),
        server.socket_path().display()
    );

    let (tx, rx) = watch::channel(false);
    tokio::spawn(async move {
        let _ = tokio::signal::ctrl_c().await;
        let _ = tx.send(true);
    });

    if let Err(e) = server.run_until_shutdown(rx).await {
        eprintln!("cmuxd: server error: {e}");
        std::process::exit(1);
    }
}
