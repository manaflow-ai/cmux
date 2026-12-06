use cmuxd::cli_ensure::{
    ServerAction, ServerCliCommand, print_help, print_version, resolve_state_dir, run_server_cli,
    session_socket_path,
};
use cmuxd::{DaemonConfig, DaemonServer, default_socket_path};
use std::path::PathBuf;
use tokio::sync::watch;

enum CliMode {
    RunDaemon(DaemonConfig),
    ServerCmd(ServerCliCommand),
    Exit(i32),
}

fn parse_args() -> Result<CliMode, String> {
    let mut socket_opt: Option<PathBuf> = None;
    let mut state_opt: Option<PathBuf> = None;
    let mut session = "cmux-app".to_string();
    let mut json_output = false;
    let mut version_requested = false;
    let mut help_requested = false;
    let mut install_key_stdin = false;
    let mut exit_with_pid: Option<u32> = None;
    let mut positional: Vec<String> = Vec::new();

    let mut args = std::env::args().skip(1);
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--socket" | "-s" => {
                let val = args.next().ok_or("--socket requires a path")?;
                socket_opt = Some(PathBuf::from(val));
            }
            "--state-dir" | "--state" => {
                let val = args.next().ok_or("--state-dir requires a path")?;
                state_opt = Some(PathBuf::from(val));
            }
            "--session" => {
                session = args.next().ok_or("--session requires a name")?;
            }
            "--json" => json_output = true,
            "--version" | "-V" => version_requested = true,
            "--help" | "-h" => help_requested = true,
            "--install-key-stdin" => install_key_stdin = true,
            "--restore-progress" | "--ws-loopback" => {}
            "--terminal-reap-grace-seconds" | "--ws-allow-origin" | "--max-seconds" => {
                let _ = args.next();
            }
            "--exit-with-pid" => {
                let val = args.next().ok_or("--exit-with-pid requires a PID")?;
                exit_with_pid = Some(val.parse::<u32>().map_err(|_| "invalid --exit-with-pid")?);
            }
            other if !other.starts_with('-') => positional.push(other.to_string()),
            other => return Err(format!("unknown argument `{other}`")),
        }
    }

    if help_requested || positional.first().map(String::as_str) == Some("help") {
        print_help();
        return Ok(CliMode::Exit(0));
    }
    if version_requested {
        print_version(json_output);
        return Ok(CliMode::Exit(0));
    }

    let state_dir = resolve_state_dir(state_opt);

    if positional.first().map(String::as_str) == Some("server") {
        let action = match positional.get(1).map(String::as_str) {
            Some("ensure") => ServerAction::Ensure,
            Some("status") => ServerAction::Status,
            Some("stop") => ServerAction::Stop,
            Some("premigrate-registry") => ServerAction::PremigrateRegistry,
            other => {
                return Err(format!(
                    "unknown server subcommand `{}`",
                    other.unwrap_or("")
                ));
            }
        };
        let socket = socket_opt.unwrap_or_else(|| session_socket_path(&session));
        return Ok(CliMode::ServerCmd(ServerCliCommand {
            action,
            session,
            socket,
            state_dir,
            json_output,
            install_key_stdin,
            exit_with_pid,
        }));
    }

    let socket_path = socket_opt.unwrap_or_else(default_socket_path);
    Ok(CliMode::RunDaemon(DaemonConfig {
        socket_path,
        state_dir,
        session_name: session,
        exit_with_pid,
    }))
}

async fn wait_for_shutdown_signal(exit_with_pid: Option<u32>) {
    let parent_exit = async move {
        if let Some(pid) = exit_with_pid {
            wait_for_pid_exit(pid).await;
        } else {
            std::future::pending::<()>().await;
        }
    };

    #[cfg(unix)]
    {
        use tokio::signal::unix::{SignalKind, signal};
        let mut sigterm = signal(SignalKind::terminate()).ok();
        tokio::select! {
            _ = tokio::signal::ctrl_c() => {}
            _ = parent_exit => {}
            _ = async {
                if let Some(ref mut s) = sigterm {
                    s.recv().await;
                } else {
                    std::future::pending::<()>().await;
                }
            } => {}
        }
    }
    #[cfg(not(unix))]
    {
        tokio::select! {
            _ = tokio::signal::ctrl_c() => {}
            _ = parent_exit => {}
        }
    }
}

async fn wait_for_pid_exit(pid: u32) {
    loop {
        tokio::time::sleep(std::time::Duration::from_millis(500)).await;
        #[cfg(unix)]
        {
            let rc = unsafe { libc::kill(pid as libc::pid_t, 0) };
            if rc != 0 {
                let err = std::io::Error::last_os_error();
                if err.raw_os_error() == Some(libc::ESRCH) {
                    return;
                }
            }
        }
        #[cfg(not(unix))]
        {
            let _ = pid;
            std::future::pending::<()>().await;
        }
    }
}

#[tokio::main(flavor = "multi_thread", worker_threads = 2)]
async fn main() {
    let mode = match parse_args() {
        Ok(m) => m,
        Err(msg) => {
            eprintln!("cmuxd: {msg}");
            std::process::exit(2);
        }
    };

    let cfg = match mode {
        CliMode::Exit(code) => std::process::exit(code),
        CliMode::ServerCmd(cmd) => {
            let code = run_server_cli(cmd).await;
            std::process::exit(code);
        }
        CliMode::RunDaemon(cfg) => cfg,
    };

    let exit_with_pid = cfg.exit_with_pid;
    let server = match DaemonServer::bind(cfg) {
        Ok(s) => s,
        Err(e) => {
            eprintln!("cmuxd: failed to bind: {e}");
            std::process::exit(1);
        }
    };

    eprintln!(
        "cmuxd {} ({}/{}) listening on {}",
        env!("CARGO_PKG_VERSION"),
        std::env::consts::OS,
        std::env::consts::ARCH,
        server.socket_path().display()
    );

    let (tx, rx) = watch::channel(false);
    tokio::spawn(async move {
        wait_for_shutdown_signal(exit_with_pid).await;
        let _ = tx.send(true);
    });

    if let Err(e) = server.run_until_shutdown(rx).await {
        eprintln!("cmuxd: server error: {e}");
        std::process::exit(1);
    }
}
