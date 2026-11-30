//! `cmux-vmd`: the host daemon. Run as root (KVM, netns, nftables).
//!
//! ```text
//! cmux-vmd --listen 127.0.0.1:7070 --token-file /etc/cmux-vmd/token \
//!          [--root /var/lib/cmux-vmd] [--firecracker /usr/local/bin/firecracker] \
//!          [--image default] [--vcpus 2] [--mem-mib 1024] [--dns 1.1.1.1] [--warm-slots 8] [--max-mem-mib N] [--idle-pause-seconds N (2)] [--disk-pause-seconds N (120)] [--no-pause-on-model-wait] [--disk-reserve-mib N] [--jailer PATH [--jail-uid-base N] [--vm-cgroup-parent PATH] [--vm-mem-overhead-mib N]] [--no-ipv6] [--pause-to-disk] [--no-evict-paused] [--lease-grace-secs N] [--shared-base] [--overlay-mib N] [--edge] [--raw-guest-io] [--no-diff-pause] [--snapshot-ttl-secs N] [--disk-budget-gib N] [--r2-env PATH] [--r2-ttl-days 14] [--r2-lifecycle-days 30] [--r2-concurrency 16]
//!          [--forward-auth-config JSON] [--ingress-listen ADDR]
//!          [--ingress-tls-listen ADDR --ingress-tls-cert PEM --ingress-tls-key PEM]
//!          [--block-smtp] [--conn-rate N] [--egress-mbit N] [--disk-mbps N] [--disk-iops N] [--egress-pool IP,IP] [--quarantine-smtp N] [--quarantine-rate N]
//!          [--forward-bind 127.0.0.1]   # where port forwards listen; loopback unless set
//! cmux-vmd fleet fill|place VxG [--host NAME=ORIGIN]... [--registry PATH] ...   (see cmux_vmd::fleet)
//! ```
//!
//! `--edge` serves edge rules (`crate::edge`): off by default.
//!
//! The front door (`cmux_vmd::ingress`) serves nothing unless `--ingress-listen` (plain HTTP,
//! behind a TLS terminator or tunnel) or `--ingress-tls-listen` is given.
//! The abuse flags are all off by default; see `net::Limits` and the hq runbook
//! `docs/cloud/autocloud-abuse-runbook.md`.

use std::path::PathBuf;

use anyhow::{Context, Result, bail};
use cmux_vmd::host::{Config, Host};

#[tokio::main]
async fn main() -> Result<()> {
    if std::env::args().nth(1).as_deref() == Some("fleet") {
        return cmux_vmd::fleet::run(std::env::args().skip(2)).await;
    }
    let mut cfg = Config::default();
    let mut listen = "127.0.0.1:7070".to_owned();
    let mut token_file: Option<PathBuf> = None;
    // The cold tier: an env file with the object store's endpoint and write key; none, no tier.
    let mut r2_env = PathBuf::from("/etc/cmux-vmd/r2.env");
    let mut ttl = cmux_vmd::tier::Ttl::default();
    let mut concurrency = 16usize;
    let mut forward_auth_config: Option<PathBuf> = None;
    let mut ingress_listen: Option<String> = None;
    let mut ingress_tls_listen: Option<String> = None;
    let mut ingress_tls_cert: Option<PathBuf> = None;
    let mut ingress_tls_key: Option<PathBuf> = None;
    let mut edge = false;
    let mut forward_bind: std::net::IpAddr = std::net::Ipv4Addr::LOCALHOST.into();
    let mut credproxy_rules: Option<PathBuf> = None;
    let mut credproxy_port: u16 = 7071;
    let mut args = std::env::args().skip(1);
    while let Some(flag) = args.next() {
        if flag == "--no-ipv6" {
            cfg.ipv6 = false;
            continue;
        }
        // Every pause writes the machine to disk (frees its RAM), not only when the host is full.
        if flag == "--pause-to-disk" {
            cfg.pause_to_disk = true;
            continue;
        }
        // Keep a guest running while it waits on a model call (no P2 pause through the proxy).
        if flag == "--no-pause-on-model-wait" {
            cfg.pause_on_model_wait = false;
            continue;
        }
        // A full host refuses creates instead of writing its longest-paused machines to disk.
        // Serve edge rules: a proxy that adds a rule's headers to a VM's calls to its domains.
        if flag == "--edge" {
            edge = true;
            continue;
        }
        if flag == "--no-evict-paused" {
            cfg.evict_paused = false;
            continue;
        }
        // One hard-linked read-only base per image plus a small writable overlay per machine.
        if flag == "--shared-base" {
            cfg.shared_base = true;
            continue;
        }
        // A second pause to disk writes the whole memory, not only the pages dirtied since the first.
        if flag == "--no-diff-pause" {
            cfg.diff_pause = false;
            continue;
        }
        // Drop guests' outbound tcp/25 (direct mail) and count the attempts.
        if flag == "--block-smtp" {
            cfg.limits.block_smtp = true;
            continue;
        }
        // Files and exec output cross the vsock as raw bytes, not base64 in JSON (Config::raw_guest_io).
        // Creates restore a base snapshot instead of cold-booting (host::boot_base).
        if flag == "--boot-from-base" {
            cfg.boot_from_base = true;
            continue;
        }
        if flag == "--raw-guest-io" {
            cfg.raw_guest_io = true;
            continue;
        }
        if flag == "-h" || flag == "--help" {
            println!(
                "usage: cmux-vmd --listen ADDR --token-file PATH [--root DIR] [--firecracker PATH] [--image NAME] [--vcpus N] [--mem-mib N] [--dns IP] [--warm-slots N] [--max-mem-mib N] [--idle-pause-seconds N (2)] [--disk-pause-seconds N (120)] [--no-pause-on-model-wait] [--disk-reserve-mib N] [--jailer PATH [--jail-uid-base N] [--vm-cgroup-parent PATH] [--vm-mem-overhead-mib N]] [--no-ipv6] [--pause-to-disk] [--no-evict-paused] [--lease-grace-secs N] [--shared-base] [--overlay-mib N] [--edge] [--credproxy-rules PATH] [--credproxy-port N] [--forward-auth-config JSON] [--ingress-listen ADDR] [--ingress-tls-listen ADDR --ingress-tls-cert PEM --ingress-tls-key PEM] [--block-smtp] [--conn-rate N] [--egress-mbit N] [--disk-mbps N] [--disk-iops N] [--egress-pool IP,IP] [--quarantine-smtp N] [--quarantine-rate N] [--forward-bind IP] [--raw-guest-io] [--boot-from-base] [--no-diff-pause] [--snapshot-ttl-secs N] [--disk-budget-gib N] [--r2-env PATH] [--r2-ttl-days 14] [--r2-lifecycle-days 30] [--r2-concurrency 16]\n       cmux-vmd fleet fill|place VxG ... (cmux-vmd fleet --help)"
            );
            return Ok(());
        }
        let value = args.next().with_context(|| format!("{flag} needs a value"))?;
        match flag.as_str() {
            "--listen" => listen = value,
            "--token-file" => token_file = Some(value.into()),
            "--forward-auth-config" => forward_auth_config = Some(value.into()),
            "--ingress-listen" => ingress_listen = Some(value),
            "--ingress-tls-listen" => ingress_tls_listen = Some(value),
            "--ingress-tls-cert" => ingress_tls_cert = Some(value.into()),
            "--ingress-tls-key" => ingress_tls_key = Some(value.into()),
            "--credproxy-rules" => credproxy_rules = Some(value.into()),
            "--credproxy-port" => credproxy_port = value.parse()?,
            "--root" => cfg.root = value.into(),
            "--disk-reserve-mib" => cfg.disk_reserve_mib = value.parse()?,
            "--firecracker" => cfg.firecracker = value.into(),
            "--image" => cfg.default_image = value,
            "--vcpus" => cfg.default_vcpus = value.parse()?,
            "--mem-mib" => cfg.default_mem_mib = value.parse()?,
            "--warm-slots" => cfg.warm_slots = value.parse()?,
            "--max-mem-mib" => cfg.max_mem_mib = value.parse()?,
            "--overlay-mib" => cfg.overlay_mib = value.parse()?,
            "--idle-pause-seconds" => cfg.idle_pause_seconds = value.parse()?,
            // Snapshots no fork read for this long are deleted (unless a template names one).
            "--snapshot-ttl-secs" => {
                cfg.snapshot_ttl = Some(std::time::Duration::from_secs(value.parse()?));
            }
            // Past this much on disk, unheld snapshots go least recently used first.
            "--disk-budget-gib" => cfg.disk_budget_bytes = value.parse::<u64>()? << 30,
            "--r2-env" => r2_env = value.into(),
            // A pushed snapshot or machine stays restorable at least this long after its push.
            "--r2-ttl-days" => ttl.ttl_days = value.parse()?,
            // The bucket's age rule on the prefix; a push rewrites chunks older than this less the TTL.
            "--r2-lifecycle-days" => ttl.lifecycle_days = value.parse()?,
            "--r2-concurrency" => concurrency = value.parse::<usize>()?.max(1),
            "--disk-pause-seconds" => cfg.disk_pause_seconds = value.parse()?,
            "--jailer" => cfg.jail = Some(cmux_vmd::jail::Jail::new(value.into())),
            "--jail-uid-base" => jail_opt(&mut cfg, "--jail-uid-base")?.uid_base = value.parse()?,
            "--vm-cgroup-parent" => {
                jail_opt(&mut cfg, "--vm-cgroup-parent")?.cgroup_parent =
                    value.trim_matches('/').to_owned();
            }
            "--vm-mem-overhead-mib" => {
                jail_opt(&mut cfg, "--vm-mem-overhead-mib")?.mem_overhead_mib = value.parse()?;
            }
            "--conn-rate" => cfg.limits.new_conns_per_sec = value.parse()?,
            "--egress-mbit" => cfg.limits.egress_mbit = value.parse()?,
            "--disk-mbps" => cfg.disk_mbps = value.parse()?,
            "--disk-iops" => cfg.disk_iops = value.parse()?,
            "--egress-pool" => {
                cfg.limits.egress_pool = value
                    .split(',')
                    .filter(|s| !s.is_empty())
                    .map(|s| s.trim().parse().with_context(|| format!("bad pool address {s:?}")))
                    .collect::<Result<_>>()?;
            }
            "--quarantine-smtp" => cfg.quarantine_smtp = value.parse()?,
            "--quarantine-rate" => cfg.quarantine_rate = value.parse()?,
            "--forward-bind" => forward_bind = value.parse()?,
            // Leases (RFD 0100 §6): a running machine the hub has not renewed this long is paused to disk.
            "--lease-grace-secs" => {
                cfg.lease_grace = Some(std::time::Duration::from_secs(value.parse()?));
            }
            "--dns" => cfg.dns = value.parse::<std::net::IpAddr>()?.to_string(),
            other => bail!("unknown flag {other}"),
        }
    }
    let token_file = token_file.context("--token-file is required")?;
    let token = std::fs::read_to_string(&token_file)
        .with_context(|| format!("read {}", token_file.display()))?
        .trim()
        .to_owned();
    if token.len() < 16 {
        bail!("the token in {} is shorter than 16 characters", token_file.display());
    }
    if ttl.ttl_days == 0 || ttl.ttl_days >= ttl.lifecycle_days {
        bail!("--r2-ttl-days must be above 0 and below --r2-lifecycle-days");
    }
    cfg.cold = cmux_vmd::host::cold::Cold::open(&r2_env, ttl, concurrency)?;
    if let Some(c) = &cfg.cold {
        eprintln!("cmux-vmd: cold tier {c:?}");
    }
    let tls_cert = match (&ingress_tls_listen, ingress_tls_cert, ingress_tls_key) {
        (None, None, None) => None,
        (Some(_), Some(cert), Some(key)) => {
            let _ = rustls::crypto::ring::default_provider().install_default();
            Some(cmux_vmd::ingress::ReloadingCert::open(&cert, &key)?)
        }
        _ => bail!("--ingress-tls-listen, --ingress-tls-cert and --ingress-tls-key go together"),
    };
    let auths = match &forward_auth_config {
        Some(p) => cmux_vmd::ingress::load_forward_auth(p)?,
        None => Default::default(),
    };
    let host = Host::open(cfg).await?;
    let listener =
        tokio::net::TcpListener::bind(&listen).await.with_context(|| format!("bind {listen}"))?;
    eprintln!("cmux-vmd: listening on {listen}, {} machines reattached", host.list().len());
    // The credential proxy (credproxy.rs): guests reach it on their gateway's host side, port
    // `--credproxy-port`; off unless a rules file is named.
    // Owns the proxy's task; it lives as long as `main`.
    let scope = cmux_scope::Scope::new("cmux-vmd credproxy");
    if let Some(path) = credproxy_rules {
        let proxy = cmux_vmd::credproxy::Proxy::new(cmux_vmd::credproxy::Rules::load(&path)?)?;
        // P2: the host pauses a guest through each of its model waits (host.rs model_wait_begin).
        let proxy = proxy.with_hook(std::sync::Arc::clone(&host) as _);
        let addr = std::net::SocketAddr::from(([0, 0, 0, 0, 0, 0, 0, 0], credproxy_port));
        let l =
            tokio::net::TcpListener::bind(addr).await.with_context(|| format!("bind {addr}"))?;
        cmux_vmd::net::allow_guest_port(credproxy_port).await?;
        eprintln!("cmux-vmd: credential proxy on guest port {credproxy_port} ({})", path.display());
        scope.spawn_named("credproxy", async move {
            if let Err(e) = cmux_vmd::credproxy::serve(l, proxy).await {
                eprintln!("cmux-vmd: credential proxy stopped: {e:#}");
            }
        });
    }
    let edge = if edge { Some(cmux_vmd::edge::Edge::open(&host.config().root)?) } else { None };
    let own =
        cmux_vmd::ownhost::OwnHost::open_with_edge(std::sync::Arc::clone(&host), edge).await?;
    let ingress = cmux_vmd::ingress::Ingress::open(
        &host.config().root,
        auths,
        std::sync::Arc::clone(&host) as std::sync::Arc<dyn cmux_vmd::ingress::Vms>,
        std::sync::Arc::new(cmux_vmd::ingress::NetnsDial),
    )?;
    ingress.spawn_sweeper();
    // Owns the front door's listeners; they end with the daemon.
    let listeners = cmux_scope::Scope::new("cmux-vmd ingress listeners");
    if let Some(addr) = &ingress_listen {
        let l =
            tokio::net::TcpListener::bind(addr).await.with_context(|| format!("bind {addr}"))?;
        eprintln!("cmux-vmd: ingress (http) on {addr}");
        let ing = std::sync::Arc::clone(&ingress);
        listeners.spawn_until_cancelled("ingress-http", async move {
            if let Err(e) = cmux_vmd::ingress::serve_plain(l, ing).await {
                eprintln!("cmux-vmd: ingress (http) stopped: {e}");
            }
        });
    }
    if let (Some(addr), Some(cert)) = (&ingress_tls_listen, tls_cert) {
        let l =
            tokio::net::TcpListener::bind(addr).await.with_context(|| format!("bind {addr}"))?;
        eprintln!("cmux-vmd: ingress (https) on {addr}");
        cert.spawn_watcher();
        let ing = std::sync::Arc::clone(&ingress);
        listeners.spawn_until_cancelled("ingress-https", async move {
            if let Err(e) = cmux_vmd::ingress::serve_tls(l, ing, cert).await {
                eprintln!("cmux-vmd: ingress (https) stopped: {e:#}");
            }
        });
    }
    let app = cmux_vmd::server::router_with(host, own, Some(ingress), token, forward_bind);
    axum::serve(listener, app).await?;
    drop(listeners);
    Ok(())
}

/// A jail option, which only means something after `--jailer`.
fn jail_opt<'a>(cfg: &'a mut Config, flag: &str) -> Result<&'a mut cmux_vmd::jail::Jail> {
    cfg.jail.as_mut().with_context(|| format!("{flag} needs --jailer PATH first"))
}
