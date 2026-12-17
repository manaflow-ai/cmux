// The crash ratchet keeps this crate at zero production panics
// (plans/cmux-next/crash-elimination.md section 6).
#![cfg_attr(
    not(test),
    deny(
        clippy::unwrap_used,
        clippy::expect_used,
        clippy::panic,
        clippy::unreachable,
        clippy::todo,
        clippy::unimplemented,
        clippy::exit
    )
)]

use std::time::{SystemTime, UNIX_EPOCH};

use anyhow::{Context, anyhow};
use cmux_relay::{Relay, RelayCommand, TicketAuthority};
use cmux_remote_protocol::{RelayPermission, RelayRole, RelayTicketClaims};

/// `cmux-relay <version> (<commit>)`. The commit changes every commit, so only this binary reads it:
/// in the library it recompiled the relay and every crate above it (acpmux, cmux-remote, cmux-tui)
/// on each new stamp (hq handbook per-commit-stamp-rebuilds-the-library.md).
fn version_string() -> String {
    let commit = option_env!("CMUX_TUI_BUILD_COMMIT")
        .filter(|commit| !commit.is_empty())
        .unwrap_or("unstamped");
    format!("{} ({commit})", env!("CARGO_PKG_VERSION"))
}

#[tokio::main]
async fn main() -> anyhow::Result<()> {
    match RelayCommand::from_process()? {
        RelayCommand::Help => {
            print!("{}", RelayCommand::help());
            Ok(())
        }
        RelayCommand::Version => {
            println!("cmux-relay {}", version_string());
            Ok(())
        }
        RelayCommand::Ticket { secret, issuer, permission, slot, lane, generation, ttl } => {
            let authority = TicketAuthority::hmac_with_issuer(secret, issuer.clone())?;
            let now = SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .map_err(|_| anyhow!("system clock is before the Unix epoch"))?
                .as_secs();
            let expires_at_unix = now
                .checked_add(ttl.as_secs())
                .ok_or_else(|| anyhow!("ticket expiry overflowed Unix time"))?;
            let role = match permission {
                RelayPermission::Register => RelayRole::Daemon,
                RelayPermission::Connect => RelayRole::Client,
                RelayPermission::Join => return Err(anyhow!("the CLI cannot mint join tickets")),
            };
            let claims = RelayTicketClaims {
                version: RelayTicketClaims::VERSION,
                issuer,
                permission,
                role,
                slot,
                circuit: None,
                lane,
                generation,
                issued_at_unix: now,
                expires_at_unix,
                grant: None,
                region: None,
                home: None,
            };
            println!("{}", authority.issue(&claims)?);
            Ok(())
        }
        RelayCommand::Serve(config) => {
            let listener = tokio::net::TcpListener::bind(config.bind)
                .await
                .with_context(|| format!("failed to bind relay at {}", config.bind))?;
            let address = listener.local_addr()?;
            if config.ticket_secret.is_none() {
                eprintln!(
                    "cmux-relay: OPEN MODE (--allow-open): any peer that reaches {address} can register \
                     or connect to any slot; development only"
                );
            }
            let relay = Relay::new(*config)?;
            let cleanup = relay.spawn_cleanup();
            let (listener, router) = relay.server_parts(listener);
            eprintln!("cmux-relay listening on {address}");
            let result = axum::serve(listener, router)
                .with_graceful_shutdown(shutdown_signal())
                .await
                .context("relay server failed");
            cleanup.abort();
            // `abort` only requests cancellation. Await the handle so the
            // cleanup task is fully stopped before the runtime begins to
            // tear down, instead of leaving its final poll implicit.
            let _ = cleanup.await;
            result
        }
    }
}

async fn shutdown_signal() {
    #[cfg(unix)]
    {
        match tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate()) {
            Ok(mut terminate) => {
                tokio::select! {
                    result = tokio::signal::ctrl_c() => {
                        let _ = result;
                    }
                    _ = terminate.recv() => {}
                }
            }
            Err(error) => {
                eprintln!("cmux-relay: no SIGTERM handler ({error}); stopping on Ctrl-C only");
                let _ = tokio::signal::ctrl_c().await;
            }
        }
    }

    #[cfg(not(unix))]
    {
        let _ = tokio::signal::ctrl_c().await;
    }
}
