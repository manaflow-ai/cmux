//! `cmux-vmd`: the host daemon. Run as root (KVM, netns, nftables).
//!
//! ```text
//! cmux-vmd --listen 127.0.0.1:7070 --token-file /etc/cmux-vmd/token \
//!          [--root /var/lib/cmux-vmd] [--firecracker /usr/local/bin/firecracker] \
//!          [--image default] [--vcpus 2] [--mem-mib 1024] [--dns 1.1.1.1] [--warm-slots 8] [--max-mem-mib N] [--idle-pause-seconds N] [--disk-reserve-mib N] [--jailer PATH [--jail-uid-base N] [--vm-cgroup-parent PATH] [--vm-mem-overhead-mib N]] [--no-ipv6] [--pause-to-disk] [--no-evict-paused] [--lease-grace-secs N] [--edge] [--raw-guest-io] [--no-diff-pause] [--snapshot-ttl-secs N] [--disk-budget-gib N] [--r2-env PATH] [--r2-ttl-days 14] [--r2-lifecycle-days 30] [--r2-concurrency 16]
//!          [--block-smtp] [--conn-rate N] [--egress-mbit N] [--egress-pool IP,IP] [--quarantine-smtp N] [--quarantine-rate N]
//!          [--forward-bind 127.0.0.1]   # where port forwards listen; loopback unless set
//! cmux-vmd fleet fill|place VxG [--host NAME=ORIGIN]... [--registry PATH] ...   (see cmux_vmd::fleet)
//! ```
//!
//! `--edge` serves edge rules (`crate::edge`): off by default.
//!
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
        if flag == "--raw-guest-io" {
            cfg.raw_guest_io = true;
            continue;
        }
        if flag == "-h" || flag == "--help" {
            println!(
                "usage: cmux-vmd --listen ADDR --token-file PATH [--root DIR] [--firecracker PATH] [--image NAME] [--vcpus N] [--mem-mib N] [--dns IP] [--warm-slots N] [--max-mem-mib N] [--idle-pause-seconds N] [--disk-reserve-mib N] [--jailer PATH [--jail-uid-base N] [--vm-cgroup-parent PATH] [--vm-mem-overhead-mib N]] [--no-ipv6] [--pause-to-disk] [--no-evict-paused] [--lease-grace-secs N] [--edge] [--credproxy-rules PATH] [--credproxy-port N] [--block-smtp] [--conn-rate N] [--egress-mbit N] [--egress-pool IP,IP] [--quarantine-smtp N] [--quarantine-rate N] [--forward-bind IP] [--raw-guest-io]\n       cmux-vmd fleet fill|place VxG ... (cmux-vmd fleet --help) [--no-diff-pause] [--snapshot-ttl-secs N] [--disk-budget-gib N] [--r2-env PATH] [--r2-ttl-days 14] [--r2-lifecycle-days 30] [--r2-concurrency 16]"
            );
            return Ok(());
        }
        let value = args.next().with_context(|| format!("{flag} needs a value"))?;
        match flag.as_str() {
            "--listen" => listen = value,
            "--token-file" => token_file = Some(value.into()),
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
    axum::serve(
        listener,
        cmux_vmd::server::router_with_forward_bind(host, own, token, forward_bind),
    )
    .await?;
    Ok(())
}

/// A jail option, which only means something after `--jailer`.
fn jail_opt<'a>(cfg: &'a mut Config, flag: &str) -> Result<&'a mut cmux_vmd::jail::Jail> {
    cfg.jail.as_mut().with_context(|| format!("{flag} needs --jailer PATH first"))
}
