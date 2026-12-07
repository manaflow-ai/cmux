use cmuxd::acp_server::{AcpServerConfig, run_acp_daemon};
use cmuxd::cli_ensure::{
    ServerAction, ServerCliCommand, print_help, print_version, read_install_key_from_stdin,
    resolve_state_dir, run_server_cli, session_socket_path,
};
use cmuxd::noise_server::NoiseServerConfig;
use cmuxd::{DaemonConfig, DaemonServer, default_socket_path};
use cmuxd_net::{PeerAuthStore, StaticKeypair};
use std::path::PathBuf;
use tokio::sync::watch;

enum CliMode {
    RunDaemon(DaemonConfig),
    ServerCmd(ServerCliCommand),
    AcpDaemon(AcpServerConfig),
    DevReaper {
        app_pid: u32,
        bundle: String,
        bundle_id: Option<String>,
        grace_ms: u64,
    },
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
    let mut app_pid: Option<u32> = None;
    let mut bundle_path = String::new();
    let mut bundle_id: Option<String> = None;
    let mut grace_ms: u64 = 5_000;
    let mut ready_fd: Option<i32> = None;
    let mut person_key_fd: Option<i32> = None;
    let mut listen_addr = "127.0.0.1:0".to_string();
    let mut noise_listen: Option<String> = None;
    let mut noise_key: Option<PathBuf> = None;
    let mut allow_peers: Vec<String> = Vec::new();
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
            "--ready-fd" => {
                let val = args.next().ok_or("--ready-fd requires an integer")?;
                ready_fd = Some(val.parse::<i32>().map_err(|_| "invalid --ready-fd")?);
            }
            "--person-key-fd" => {
                let val = args.next().ok_or("--person-key-fd requires an integer")?;
                person_key_fd = Some(val.parse::<i32>().map_err(|_| "invalid --person-key-fd")?);
            }
            "--listen" => {
                listen_addr = args.next().ok_or("--listen requires host:port")?;
            }
            "--noise-listen" => {
                noise_listen = Some(args.next().ok_or("--noise-listen requires host:port")?);
            }
            "--noise-key" => {
                let val = args.next().ok_or("--noise-key requires a path")?;
                noise_key = Some(PathBuf::from(val));
            }
            "--allow-peer" => {
                let val = args
                    .next()
                    .ok_or("--allow-peer requires a base64 public key")?;
                allow_peers.push(val);
            }
            "--json" => json_output = true,
            "--version" | "-V" => version_requested = true,
            "--help" | "-h" => help_requested = true,
            "--install-key-stdin" => install_key_stdin = true,
            "--restore-progress" | "--ws-loopback" | "--status" => {}
            "--terminal-reap-grace-seconds" | "--ws-allow-origin" | "--max-seconds" | "--limit" => {
                let _ = args.next();
            }
            "--bundle-id" => {
                bundle_id = Some(args.next().ok_or("--bundle-id requires a value")?);
            }
            "--grace-ms" => {
                let val = args.next().ok_or("--grace-ms requires milliseconds")?;
                grace_ms = val.parse::<u64>().map_err(|_| "invalid --grace-ms")?;
            }
            "--app-pid" => {
                let val = args.next().ok_or("--app-pid requires a PID")?;
                app_pid = Some(val.parse::<u32>().map_err(|_| "invalid --app-pid")?);
            }
            "--bundle" => {
                bundle_path = args.next().ok_or("--bundle requires a path")?;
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

    if positional.first().map(String::as_str) == Some("__dev-reaper") {
        return Ok(CliMode::DevReaper {
            app_pid: app_pid.unwrap_or(0),
            bundle: bundle_path,
            bundle_id,
            grace_ms,
        });
    }

    if positional.first().map(String::as_str) == Some("__adopt-build-homes") {
        return Ok(CliMode::Exit(0));
    }

    if positional.first().map(String::as_str) == Some("device") {
        match positional.get(1).map(String::as_str) {
            Some("list") => println!(
                "{{\"network\":{{\"kind\":\"none\",\"up\":false}},\"devices\":[],\"available\":[],\"invites\":[]}}"
            ),
            Some("audit") => println!("{{\"entries\":[]}}"),
            _ => println!("{{\"ok\":true}}"),
        }
        return Ok(CliMode::Exit(0));
    }

    if positional.first().map(String::as_str) == Some("acp") {
        if positional.get(1).map(String::as_str) == Some("host") {
            match positional.get(2).map(String::as_str) {
                Some("candidates") => println!("{{\"candidates\":[]}}"),
                Some("join") => println!("{{\"status\":\"none\",\"peers\":[]}}"),
                Some("ls") => println!("{{\"peers\":[]}}"),
                Some("rm") => println!("{{\"removed\":false}}"),
                _ => println!("{{\"ok\":true}}"),
            }
            return Ok(CliMode::Exit(0));
        }
        println!("{{\"ok\":true}}");
        return Ok(CliMode::Exit(0));
    }

    if positional.first().map(String::as_str) == Some("daemon")
        && positional.get(1).map(String::as_str) == Some("run")
    {
        let home_dir = std::env::var("ACPMUX_HOME")
            .ok()
            .filter(|s| !s.is_empty())
            .map(PathBuf::from)
            .unwrap_or_else(|| {
                let base = std::env::var("HOME")
                    .or_else(|_| std::env::var("USERPROFILE"))
                    .unwrap_or_else(|_| "/tmp".to_string());
                PathBuf::from(base).join(".acpmux")
            });
        let socket_path = socket_opt
            .or_else(|| {
                std::env::var("ACPMUX_SOCKET")
                    .ok()
                    .filter(|s| !s.is_empty())
                    .map(PathBuf::from)
            })
            .unwrap_or_else(|| home_dir.join("acpmux.sock"));
        let owner_app_pid = std::env::var("ACPMUX_OWNER_APP_PID")
            .ok()
            .and_then(|s| s.parse::<u32>().ok())
            .or(exit_with_pid);
        return Ok(CliMode::AcpDaemon(AcpServerConfig {
            home_dir,
            socket_path,
            listen_addr,
            ready_fd,
            person_key_fd,
            owner_app_pid,
        }));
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

    if !positional.is_empty() {
        return Err(format!("unknown subcommand `{}`", positional.join(" ")));
    }

    let noise = if let Some(listen_addr) = noise_listen {
        let key_path = noise_key.unwrap_or_else(|| {
            state_dir
                .clone()
                .unwrap_or_else(|| PathBuf::from("/tmp/cmuxd-v2"))
                .join("noise-host.key")
        });
        let keypair = StaticKeypair::load_or_create(&key_path)
            .map_err(|e| format!("failed to load noise key {}: {e}", key_path.display()))?;
        let mut auth = PeerAuthStore::new();
        for raw in &allow_peers {
            let pk = StaticKeypair::decode_public_b64(raw)
                .map_err(|e| format!("invalid --allow-peer key: {e}"))?;
            auth.allow_peer(pk, "cli-peer");
        }
        Some(NoiseServerConfig {
            listen_addr,
            keypair,
            auth,
        })
    } else {
        None
    };

    let install_key = if install_key_stdin {
        read_install_key_from_stdin()
    } else {
        None
    };
    let socket_path = socket_opt.unwrap_or_else(default_socket_path);
    Ok(CliMode::RunDaemon(DaemonConfig {
        socket_path,
        state_dir,
        session_name: session,
        exit_with_pid,
        noise,
        install_key,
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
        CliMode::DevReaper {
            app_pid,
            bundle,
            bundle_id,
            grace_ms,
        } => {
            #[cfg(unix)]
            unsafe {
                libc::signal(libc::SIGHUP, libc::SIG_IGN);
                libc::signal(libc::SIGINT, libc::SIG_IGN);
            }
            if app_pid > 1 {
                wait_for_pid_exit(app_pid).await;
            }
            let _ = cmuxd::dev_reaper::reap_bundle(
                &bundle,
                bundle_id.as_deref(),
                std::time::Duration::from_millis(grace_ms),
            );
            std::process::exit(0);
        }
        CliMode::AcpDaemon(acp_cfg) => {
            let (tx, rx) = watch::channel(false);
            let owner = acp_cfg.owner_app_pid;
            tokio::spawn(async move {
                wait_for_shutdown_signal(owner).await;
                let _ = tx.send(true);
            });
            let code = run_acp_daemon(acp_cfg, rx).await;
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
