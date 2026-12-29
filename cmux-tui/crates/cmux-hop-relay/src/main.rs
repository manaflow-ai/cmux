// The crash ratchet keeps this crate at zero production panics.
#![cfg_attr(
    not(test),
    deny(
        clippy::unwrap_used,
        clippy::expect_used,
        clippy::panic,
        clippy::unreachable,
        clippy::todo,
        clippy::unimplemented,
        clippy::exit,
        clippy::indexing_slicing
    )
)]

use std::net::SocketAddr;
use std::time::Duration;

use anyhow::{Context, anyhow, bail};
use cmux_hop_relay::forward::Forwarder;
use cmux_hop_relay::server::{Pop, PopConfig, serve_health};
use cmux_hop_relay::ticket::{TicketAuthority, unix_now};

const HELP: &str = "\
cmux-hop-relay: hop/1 UDP relay PoP (docs/cmux-next/relay-pop-hop.md)

  cmux-hop-relay serve --bind ADDR (--secret-file F | --open) [--public-ip IP]
                       [--leg-rate-kbit N] [--lifetime-s N] [--health ADDR] [--stats-every-ms N]
                       [--relay-bind-ip IP] [--handoff-socket PATH] [--take-over PATH]
      BIND allocations on ADDR; each gets a relayed UDP port on --public-ip (default ADDR's IP).
      [--relay-bind-ip IP] binds relayed ports on IP and still reports --public-ip (1:1 NAT).
      --open takes any ticket (netlab only). --leg-rate-kbit drains the phone leg at N kbit/s
      (0: unlimited) so R5 coalescing engages under congestion. --health serves per-leg stats
      as JSON; --stats-every-ms logs one `hop-relay stats {json}` line per allocation.
      Zero-downtime upgrade (RFD 0142 M3, off unless set): --handoff-socket PATH listens for a
      successor there; a new build started with --take-over PATH takes the running PoP's UDP
      sockets and every allocation's leg state from it (SCM_RIGHTS), and the old one exits.
      --take-over ignores --bind: the socket is the old PoP's.
  cmux-hop-relay ticket --secret-file F --session S [--ttl-s N]
  cmux-hop-relay forward --phone ADDR --mac ADDR
      Plain UDP forwarder (today's TURN data plane), the bench's BEFORE.
  cmux-hop-relay stun-check HOST:PORT [--tries N] [--timeout-ms N]
      Ask a PoP's control port for this host's public address (RFD 0223 regional broker):
      one JSON line (answered, reflexive, rtt_ms_p50/p95); exit 1 unless every try answered.
";

fn args() -> Vec<String> {
    std::env::args().skip(1).collect()
}

fn flag<'a>(args: &'a [String], name: &str) -> Option<&'a str> {
    args.iter()
        .position(|a| a == name)
        .and_then(|i| args.get(i.saturating_add(1)))
        .map(String::as_str)
}

fn parse<T: std::str::FromStr>(args: &[String], name: &str, default: T) -> anyhow::Result<T> {
    match flag(args, name) {
        None => Ok(default),
        Some(v) => v.parse().map_err(|_| anyhow!("bad value for {name}: {v}")),
    }
}

fn secret(args: &[String]) -> anyhow::Result<Vec<u8>> {
    let path = flag(args, "--secret-file").ok_or_else(|| anyhow!("--secret-file or --open"))?;
    let text = std::fs::read_to_string(path).with_context(|| format!("read {path}"))?;
    Ok(text.trim().as_bytes().to_vec())
}

/// Binds the health listener, retrying `AddrInUse` for up to `patience`.
async fn bind_health(addr: &str, patience: Duration) -> std::io::Result<tokio::net::TcpListener> {
    let now = std::time::Instant::now();
    let deadline = now.checked_add(patience).unwrap_or(now);
    loop {
        match tokio::net::TcpListener::bind(addr).await {
            Err(e)
                if e.kind() == std::io::ErrorKind::AddrInUse
                    && std::time::Instant::now() < deadline =>
            {
                tokio::time::sleep(Duration::from_millis(50)).await;
            }
            other => return other,
        }
    }
}

#[tokio::main]
async fn main() -> anyhow::Result<()> {
    let args = args();
    match args.first().map(String::as_str) {
        Some("serve") => {
            let bind: SocketAddr = parse(&args, "--bind", "0.0.0.0:3479".parse()?)?;
            let authority = if args.iter().any(|a| a == "--open") {
                eprintln!("cmux-hop-relay: OPEN MODE (--open): any ticket binds; development only");
                TicketAuthority::open()
            } else {
                TicketAuthority::hmac(secret(&args)?)?
            };
            let config = PopConfig {
                bind,
                public_ip: parse(&args, "--public-ip", bind.ip())?,
                relay_bind_ip: flag(&args, "--relay-bind-ip")
                    .map(str::parse)
                    .transpose()
                    .map_err(|_| anyhow!("bad value for --relay-bind-ip"))?,
                authority,
                leg_rate_kbit: parse(&args, "--leg-rate-kbit", 0)?,
                lifetime: Duration::from_secs(parse(&args, "--lifetime-s", 600)?),
                max_allocations: parse(&args, "--max-allocations", 4096)?,
                stats_every: Duration::from_millis(parse(&args, "--stats-every-ms", 0)?),
                #[cfg(unix)]
                handoff_socket: flag(&args, "--handoff-socket").map(std::path::PathBuf::from),
            };
            #[cfg(unix)]
            let pop = match flag(&args, "--take-over") {
                Some(from) => Pop::take_over(config.clone(), std::path::Path::new(from))
                    .await
                    .with_context(|| format!("take over from {from}"))?,
                None => Pop::bind(config.clone()).await.with_context(|| format!("bind {bind}"))?,
            };
            #[cfg(not(unix))]
            let pop = Pop::bind(config.clone()).await.with_context(|| format!("bind {bind}"))?;
            let health_scope = cmux_scope::Scope::new("cmux-hop-relay main");
            if let Some(health) = flag(&args, "--health") {
                // After a take-over the predecessor holds this port until it
                // has sent everything and exited: wait for it, briefly.
                let patience = if flag(&args, "--take-over").is_some() {
                    Duration::from_secs(5)
                } else {
                    Duration::ZERO
                };
                let listener = bind_health(health, patience)
                    .await
                    .with_context(|| format!("bind {health}"))?;
                health_scope.spawn_until_cancelled(
                    "hop-relay health",
                    serve_health(listener, pop.reports()),
                );
            }
            eprintln!(
                "cmux-hop-relay listening on {} (relayed ports on {}, phone leg {} kbit/s)",
                pop.local_addr()?,
                config.public_ip,
                config.leg_rate_kbit
            );
            tokio::select! {
                r = pop.run() => r?,
                _ = tokio::signal::ctrl_c() => {}
            }
            Ok(())
        }
        Some("ticket") => {
            let authority = TicketAuthority::hmac(secret(&args)?)?;
            let session = flag(&args, "--session").ok_or_else(|| anyhow!("--session"))?;
            let ttl: u64 = parse(&args, "--ttl-s", 3600)?;
            println!("{}", authority.issue(session, unix_now()?.saturating_add(ttl))?);
            Ok(())
        }
        Some("forward") => {
            let phone: SocketAddr =
                flag(&args, "--phone").ok_or_else(|| anyhow!("--phone"))?.parse()?;
            let mac: SocketAddr = flag(&args, "--mac").ok_or_else(|| anyhow!("--mac"))?.parse()?;
            let f = Forwarder::bind(phone, mac).await?;
            eprintln!(
                "cmux-hop-relay forward: phone {} <-> mac {}",
                f.phone_addr()?,
                f.mac_addr()?
            );
            tokio::select! {
                r = f.run() => r?,
                _ = tokio::signal::ctrl_c() => {}
            }
            Ok(())
        }
        Some("stun-check") => {
            let target = args
                .get(1)
                .filter(|a| !a.starts_with("--"))
                .ok_or_else(|| anyhow!("stun-check HOST:PORT"))?;
            let tries: usize = parse(&args, "--tries", 5)?;
            let wait = Duration::from_millis(parse(&args, "--timeout-ms", 2000)?);
            let report = cmux_hop_relay::stun_check::check(target, tries.max(1), wait).await?;
            println!("{}", report.json());
            if report.answered() < report.tries.len() {
                bail!(
                    "{} of {} binding requests to {} answered",
                    report.answered(),
                    report.tries.len(),
                    report.target
                );
            }
            Ok(())
        }
        Some("help" | "--help" | "-h") | None => {
            print!("{HELP}");
            Ok(())
        }
        Some(other) => bail!("unknown command {other}\n{HELP}"),
    }
}
