//! `cmux host git-cache serve|credential` (and the tests' entry).
//!
//! `serve [--listen ADDR] [--upstream URL] [--edge URL] [--tenant T] [--cache DIR] [--max-bytes BYTES] [--peer URL]...
//!        [--include PATH --helper CMD] [--cargo-config PATH] [--stats PATH]`: listens, then writes the include (when given)
//! and the base file beside it (`gitconfig::base_path`), and removes both on SIGTERM or SIGINT; the same for
//! `--cargo-config` (`crates`).

use std::net::SocketAddr;
use std::path::PathBuf;
use std::time::Duration;

use crate::gitconfig;
use crate::server::{Config, State, app};

pub const USAGE: &str = "usage: cmux host git-cache serve [--listen ADDR] [--upstream URL] [--edge URL] [--tenant T] [--cache DIR] [--max-bytes BYTES] [--peer URL]... [--include PATH --helper CMD] [--cargo-config PATH] [--stats PATH] | credential get|store|erase";

pub struct Serve {
    pub cfg: Config,
    pub include: Option<PathBuf>,
    pub helper: Option<String>,
    pub cargo_config: Option<PathBuf>,
}

pub fn parse_serve(args: &[String]) -> Result<Serve, String> {
    parse_serve_with_env(args, std::env::var(crate::mirror::MAX_BYTES_ENV).ok().as_deref())
}

fn parse_serve_with_env(args: &[String], max_bytes_env: Option<&str>) -> Result<Serve, String> {
    let mut cfg = Config::new(PathBuf::from("/var/cache/cmux/git-cache"));
    if let Some(raw) = max_bytes_env.map(str::trim).filter(|v| !v.is_empty()) {
        cfg.mirror_cap =
            raw.parse().map_err(|e| format!("{}: {e}", crate::mirror::MAX_BYTES_ENV))?;
    }
    let (mut include, mut helper, mut cargo_config) = (None, None, None);
    let mut it = args.iter();
    while let Some(arg) = it.next() {
        let mut value = || it.next().cloned().ok_or_else(|| format!("{arg} needs a value"));
        match arg.as_str() {
            "--listen" => {
                cfg.listen =
                    value()?.parse::<SocketAddr>().map_err(|e| format!("--listen: {e}"))?;
            }
            "--upstream" => cfg.upstream = value()?,
            "--edge" => cfg.edge = Some(value()?),
            "--tenant" => cfg.tenant = value()?,
            "--cache" => cfg.cache_root = PathBuf::from(value()?),
            "--max-bytes" => {
                cfg.mirror_cap = value()?.parse().map_err(|e| format!("--max-bytes: {e}"))?;
            }
            "--peer" => cfg.peers.push(value()?),
            "--crates-index" => cfg.crates_index = value()?,
            "--crates-dl" => cfg.crates_dl = value()?,
            "--auth-ttl-seconds" => {
                cfg.auth_ttl = Duration::from_secs(
                    value()?.parse().map_err(|e| format!("--auth-ttl-seconds: {e}"))?,
                );
            }
            "--include" => include = Some(PathBuf::from(value()?)),
            "--stats" => cfg.stats_file = Some(PathBuf::from(value()?)),
            "--helper" => helper = Some(value()?),
            "--cargo-config" => cargo_config = Some(PathBuf::from(value()?)),
            other => return Err(format!("unknown argument {other}")),
        }
    }
    if include.is_some() && helper.is_none() {
        return Err("--include needs --helper".to_owned());
    }
    if cfg.stats_file.is_none() {
        cfg.stats_file = include.as_ref().and_then(|p| p.parent()).map(|d| d.join("stats.json"));
    }
    Ok(Serve { cfg, include, helper, cargo_config })
}

pub async fn serve(opts: Serve) -> Result<(), String> {
    let state = State::new(opts.cfg.clone())?;
    let listener = tokio::net::TcpListener::bind(opts.cfg.listen)
        .await
        .map_err(|e| format!("bind {}: {e}", opts.cfg.listen))?;
    let port = listener.local_addr().map_err(|e| e.to_string())?.port();
    if let (Some(path), Some(helper)) = (&opts.include, &opts.helper) {
        gitconfig::write_include(path, &gitconfig::include_text(port, helper))
            .map_err(|e| format!("write {}: {e}", path.display()))?;
        let base = gitconfig::base_path(path);
        gitconfig::write_include(&base, &gitconfig::base_text(port))
            .map_err(|e| format!("write {}: {e}", base.display()))?;
    }
    if let Some(path) = &opts.cargo_config {
        match crate::crates::write_cargo_config(path, port) {
            Ok(true) => eprintln!("git-cache: crates.io served through {}", path.display()),
            Ok(false) => {
                eprintln!("git-cache: crates cache off ({})", crate::crates::DISABLED_FILE);
            }
            Err(e) => eprintln!("git-cache: crates cache: write {}: {e}", path.display()),
        }
    }
    eprintln!(
        "git-cache: listening on 127.0.0.1:{port} upstream={} tenant={} peers={}",
        opts.cfg.upstream,
        opts.cfg.tenant,
        opts.cfg.peers.len()
    );
    let shutdown = async {
        tokio::select! {
            _ = tokio::signal::ctrl_c() => {}
            () = terminated() => {}
        }
    };
    let result = axum::serve(listener, app(state))
        .with_graceful_shutdown(shutdown)
        .await
        .map_err(|e| e.to_string());
    if let Some(path) = &opts.include {
        gitconfig::remove_include(path);
    }
    if let Some(path) = &opts.cargo_config {
        crate::crates::remove_cargo_config(path);
    }
    result
}

/// SIGTERM, on Unix; elsewhere (Windows) only Ctrl-C stops the server, so this never resolves.
#[cfg(unix)]
async fn terminated() {
    match tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate()) {
        Ok(mut term) => {
            term.recv().await;
        }
        Err(_) => std::future::pending().await,
    }
}

#[cfg(not(unix))]
async fn terminated() {
    std::future::pending::<()>().await;
}

/// Entry for `cmux host git-cache <args>`.
pub fn run(args: &[String]) -> u8 {
    match args.split_first() {
        Some((verb, rest)) if verb == "serve" => {
            let opts = match parse_serve(rest) {
                Ok(opts) => opts,
                Err(e) => {
                    eprintln!("cmux host git-cache: {e}\n{USAGE}");
                    return 2;
                }
            };
            let include = opts.include.clone();
            let cargo_config = opts.cargo_config.clone();
            let runtime = match tokio::runtime::Builder::new_multi_thread()
                .worker_threads(2)
                .enable_all()
                .build()
            {
                Ok(rt) => rt,
                Err(e) => {
                    eprintln!("cmux host git-cache: runtime: {e}");
                    return 1;
                }
            };
            match runtime.block_on(serve(opts)) {
                Ok(()) => 0,
                Err(e) => {
                    if let Some(path) = &include {
                        gitconfig::remove_include(path);
                    }
                    if let Some(path) = &cargo_config {
                        crate::crates::remove_cargo_config(path);
                    }
                    eprintln!("cmux host git-cache: {e}");
                    1
                }
            }
        }
        Some((verb, rest)) if verb == "credential" => {
            crate::credential::run(rest.first().map_or("", String::as_str))
        }
        _ => {
            eprintln!("{USAGE}");
            2
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn args(xs: &[&str]) -> Vec<String> {
        xs.iter().map(|s| (*s).to_owned()).collect()
    }

    #[test]
    fn parse_serve_reads_max_bytes_from_env_and_flag() {
        let def = parse_serve_with_env(&args(&[]), None).unwrap();
        assert_eq!(def.cfg.mirror_cap, crate::mirror::DEFAULT_CAP);

        let from_env = parse_serve_with_env(&args(&[]), Some("1073741824")).unwrap();
        assert_eq!(from_env.cfg.mirror_cap, 1_073_741_824);

        let flag_wins =
            parse_serve_with_env(&args(&["--max-bytes", "0"]), Some("1073741824")).unwrap();
        assert_eq!(flag_wins.cfg.mirror_cap, 0);

        assert!(parse_serve_with_env(&args(&["--max-bytes", "nope"]), None).is_err());
        assert!(parse_serve_with_env(&args(&[]), Some("nope")).is_err());
    }
}
