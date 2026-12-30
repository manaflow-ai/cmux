//! `cmux-tui wg hub`: one WireGuard tunnel shared by every sidecar on the
//! machine, plus the control socket for path events and datagram ports
//! (transport.md 12a).

use super::*;
use crate::block_on::BlockOnErased as _;

struct WgHubFlags {
    config: PathBuf,
    socket: PathBuf,
    control: Option<PathBuf>,
    probes: bool,
    send_buffer: Option<usize>,
    exit_with_parent: bool,
    client_token_stdin: bool,
}

fn parse_wg_hub_flags(args: &[String]) -> anyhow::Result<WgHubFlags> {
    let mut config = None;
    let mut socket = None;
    let mut control = None;
    let mut probes = false;
    let mut send_buffer = None;
    let mut exit_with_parent = false;
    let mut client_token_stdin = false;
    let mut index = 0;
    while index < args.len() {
        let argument = args[index].as_str();
        index += 1;
        let mut value = |name: &str| -> anyhow::Result<PathBuf> {
            let value = args
                .get(index)
                .cloned()
                .ok_or_else(|| anyhow!(catalog().remote_client.option_needs_value(name)))?;
            index += 1;
            Ok(PathBuf::from(value))
        };
        match argument {
            "--config" => {
                if config.replace(value("--config")?).is_some() {
                    return Err(anyhow!(catalog().remote_client.option_once("--config")));
                }
            }
            "--socket" => {
                if socket.replace(value("--socket")?).is_some() {
                    return Err(anyhow!(catalog().remote_client.option_once("--socket")));
                }
            }
            "--control" => {
                if control.replace(value("--control")?).is_some() {
                    return Err(anyhow!(catalog().remote_client.option_once("--control")));
                }
            }
            "--probes" => probes = true,
            "--send-buffer" => {
                let raw = value("--send-buffer")?;
                let bytes = raw.to_str().and_then(|text| text.parse::<usize>().ok());
                let Some(bytes) = bytes.filter(|bytes| SEND_BUFFER_RANGE.contains(bytes)) else {
                    let message =
                        catalog().remote_client.invalid_option_value("--send-buffer", "BYTES");
                    return Err(anyhow!(message));
                };
                if send_buffer.replace(bytes).is_some() {
                    return Err(anyhow!(catalog().remote_client.option_once("--send-buffer")));
                }
            }
            "--exit-with-parent" => exit_with_parent = true,
            "--client-token-stdin" => client_token_stdin = true,
            "-h" | "--help" => return Err(anyhow!(catalog().remote_client.help_invalid_options)),
            other => return Err(anyhow!(catalog().remote_client.unknown_option(other))),
        }
    }
    Ok(WgHubFlags {
        config: config
            .ok_or_else(|| anyhow!(catalog().remote_client.wg_hub_option_required("--config")))?,
        socket: socket
            .ok_or_else(|| anyhow!(catalog().remote_client.wg_hub_option_required("--socket")))?,
        control,
        probes,
        send_buffer,
        exit_with_parent,
        client_token_stdin,
    })
}

/// `cmux-tui wg hub --config <wg-quick | -> --socket <unix path> [--control
/// <unix path>] [--probes] [--send-buffer <bytes>] [--client-token-stdin]`: own one WireGuard tunnel and serve SOCKS5 CONNECT for
/// sidecars on a Unix socket, plus, with `--control`, path events and the
/// datagram service (transport.md 12a). `--client-token-stdin` reads a client
/// token as stdin's first line and serves only clients that present it;
/// `--config -` then reads the config from the rest of stdin, so the private
/// key needs no file. The starter keeps the token, so a restarted hub accepts
/// the clients it already handed it to.
///
/// Prints one JSON readiness line, then runs until SIGTERM, SIGINT, or the
/// opted-in parent lifecycle ends. It removes the socket on the way out.
/// Every error before readiness exits non-zero through the caller.
pub(super) fn run_wg(args: &[String]) -> anyhow::Result<()> {
    let after_action = args.get(1..).unwrap_or_default();
    match args.first().map(String::as_str) {
        Some("hub") => {}
        Some("dial") => return run_wg_dial(after_action),
        Some(action) => return Err(anyhow!(catalog().remote_client.unknown_action("wg", action))),
        None => return Err(anyhow!(catalog().remote_client.wg_hub_help)),
    }
    let flags = parse_wg_hub_flags(after_action)?;
    // A client is a descriptor, and the hub has as many slots as the 256 a Mac program starts
    // with. Out of descriptors it could not take a client off the socket's queue to refuse it, and
    // whoever checks the hub would read that silence as a frozen one (carrier/tunnel.rs).
    if let Err(error) = cmux_tui_core::raise_open_file_limit(cmux_tui_core::OPEN_FILE_LIMIT_CEILING)
    {
        crate::client_log::stderr_log!("wg-hub", "cannot raise the open-file limit: {error}");
    }
    // The token is stdin's first line, before a `--config -` config.
    let token = if flags.client_token_stdin {
        Some(read_hub_token_line(&mut io::stdin().lock())?)
    } else {
        None
    };
    let owner = flags.exit_with_parent.then(current_parent_process_id);
    let async_runtime = tokio_runtime()?;
    let (net, paths) = start_wireguard_hub_tunnel(
        &async_runtime,
        &flags.config,
        HubTunnel {
            probes: flags.probes,
            send_buffer: Some(flags.send_buffer.unwrap_or(cmux_wg::MIN_SEND_BUFFER)),
        },
        WIREGUARD_HUB_START_TIMEOUT,
    )?;
    async_runtime
        .block_on_erased(net.wait_for_handshake(WIREGUARD_HUB_HANDSHAKE_TIMEOUT))
        .map_err(|error| {
            anyhow!(catalog().remote_client.wireguard_start_failed(&error.to_string()))
        })?;
    let mut hub = async_runtime
        .block_on_erased(cmux_remote::wireguard_hub::serve_wireguard_hub(
            Arc::clone(&net),
            flags.socket,
            token,
        ))
        .map_err(|error| {
            anyhow!(catalog().remote_client.wireguard_hub_serve_failed(&error.to_string()))
        })?;
    let control = match flags.control {
        Some(path) => Some(
            async_runtime
                .block_on_erased(cmux_remote::wireguard_hub_control::serve_hub_control(
                    net,
                    Some(paths),
                    path,
                ))
                .map_err(|error| {
                    anyhow!(catalog().remote_client.wireguard_hub_serve_failed(&error.to_string()))
                })?,
        ),
        None => None,
    };
    let mut ready = serde_json::json!({
        "event": "hub-ready",
        "socket": hub.path().display().to_string(),
        "routes": hub.routes().iter().map(ToString::to_string).collect::<Vec<_>>(),
    });
    if let Some(control) = &control {
        ready.set("control", serde_json::json!(control.path().display().to_string()));
    }
    println!("{}", serde_json::to_string(&ready)?);
    let _ = io::stdout().flush();
    let ended = async_runtime.block_on_erased(async {
        let asked = async {
            if let Some(owner) = owner {
                tokio::select! {
                    result = crate::wait_for_shutdown_signal_async() => result,
                    _ = wait_for_parent_exit(owner) => Ok(()),
                }
            } else {
                crate::wait_for_shutdown_signal_async().await
            }
        };
        tokio::select! {
            result = asked => result.map(|()| None),
            error = hub.ended() => Ok(Some(error)),
        }
    });
    if let Ok(Some(error)) = &ended {
        // The hub cannot serve any more: this process ends, and whoever started it starts another.
        // Without waiting for its threads, as the tunnel's may be the one that is stuck.
        drop((hub, control));
        async_runtime.shutdown_background();
        return Err(anyhow!(
            catalog().remote_client.wireguard_hub_serve_failed(&error.to_string())
        ));
    }
    ended.map_err(|error| {
        anyhow!(catalog().remote_client.wireguard_hub_signal_failed(&error.to_string()))
    })?;
    // Stop both even when the first fails; report the first failure.
    let control = control.map(|control| async_runtime.block_on_erased(control.shutdown()));
    let hub = async_runtime.block_on_erased(hub.shutdown());
    for result in [control.unwrap_or(Ok(())), hub] {
        result.map_err(|error| {
            anyhow!(catalog().remote_client.wireguard_hub_serve_failed(&error.to_string()))
        })?;
    }
    Ok(())
}

/// `cmux wg dial --hub PATH HOST PORT`: one TCP stream to HOST:PORT through a running hub,
/// on stdin and stdout, for an ssh `ProxyCommand` (`ssh -o ProxyCommand='cmux wg dial --hub
/// PATH %h %p' cmux@10.0.0.7`). HOST is
/// an address inside the hub's AllowedIPs, as the hub dials nothing else. Exits when either
/// side ends.
fn run_wg_dial(args: &[String]) -> anyhow::Result<()> {
    let [flag, hub, host, port] = args else { return Err(anyhow!(WG_DIAL_USAGE)) };
    let port = port.parse::<u16>().ok().filter(|port| *port > 0);
    let (true, Some(port)) = (flag == "--hub", port) else { return Err(anyhow!(WG_DIAL_USAGE)) };
    let runtime = tokio_runtime()?;
    // SIGINT, SIGTERM or SIGHUP (ssh going away) ends the bridge even on a quiet connection.
    let result = runtime.block_on_erased(async {
        tokio::select! {
            result = bridge_through_hub(
                Path::new(hub),
                host,
                port,
                tokio::io::stdin(),
                tokio::io::stdout(),
            ) => result,
            result = crate::wait_for_shutdown_signal_async() => {
                result.map_err(|error| anyhow!("{error}"))
            }
        }
    });
    // Tokio reads stdin on a thread that cannot be cancelled: do not wait for its next byte.
    runtime.shutdown_background();
    result
}

const WG_DIAL_USAGE: &str = "USAGE: cmux wg dial --hub PATH HOST PORT";

async fn bridge_through_hub<R, W>(
    hub: &Path,
    host: &str,
    port: u16,
    mut input: R,
    mut output: W,
) -> anyhow::Result<()>
where
    R: tokio::io::AsyncRead + Unpin,
    W: tokio::io::AsyncWrite + Unpin,
{
    use tokio::io::{AsyncWriteExt, copy, split};
    let stream =
        SocksDialer::new(hub).dial(host, port).await.map_err(|error| anyhow!("{error}"))?;
    let (mut from_peer, mut to_peer) = split(stream);
    // The end of the input half-closes the stream and the peer's answer still drains: the
    // bridge ends when the peer closes (or output fails, e.g. ssh stopped reading), or on an
    // upload error.
    let upload = async {
        copy(&mut input, &mut to_peer).await?;
        to_peer.shutdown().await?;
        std::future::pending::<io::Result<()>>().await
    };
    let download = async {
        copy(&mut from_peer, &mut output).await?;
        output.shutdown().await
    };
    tokio::select! {
        result = upload => result?,
        result = download => result?,
    }
    Ok(())
}

/// The `--send-buffer` values the hub accepts. Below the minimum, macOS
/// would refuse full-size datagrams. Above the maximum, macOS refuses the
/// option, and a bigger buffer only moves the queue back into the kernel.
/// Linux silently limits the value to `net.core.wmem_max` (about 208 KiB by
/// default), so there the effective upper bound is usually lower.
const SEND_BUFFER_RANGE: std::ops::RangeInclusive<usize> =
    cmux_wg::MIN_SEND_BUFFER..=4 * 1024 * 1024;

/// How the hub's tunnel is started.
#[derive(Clone, Copy, Default)]
struct HubTunnel {
    probes: bool,
    send_buffer: Option<usize>,
}

/// Starts the hub's tunnel with a deadline around endpoint resolution and UDP
/// setup. A DNS/network stall must produce a child error so the app can retry,
/// rather than leaving the Unix socket absent until the app-side readiness
/// timeout.
///
/// The hub's tunnel: one UDP path under a one-path multipath, so path events
/// come from the selector (transport.md 12a). The hub's peer today is the
/// device's cloud-region tunnel. Probes run only with `--probes`: they need
/// a peer that answers them (a cmux endpoint at the config's `PeerAddress`,
/// or the base of its first allowed network); a plain WireGuard gateway does
/// not, and unanswered probes would report a working path as lossy.
///
/// `send_buffer` shrinks the UDP socket's send buffer so a backlog forms in
/// the engine's priority queues instead of the kernel. The hub uses the
/// smallest buffer unless `--send-buffer` asks for more: under a 20 Mbit/s
/// bottleneck it cut media's wait during a bulk upload from about 33 ms to
/// about 8 ms (p50) without changing upload throughput (fs round 6).
fn start_wireguard_hub_tunnel(
    runtime: &tokio::runtime::Runtime,
    path: &Path,
    options: HubTunnel,
    timeout: Duration,
) -> anyhow::Result<(Arc<cmux_wg::WgNet>, cmux_wg::MultipathControl)> {
    let mut config = if path == Path::new("-") {
        read_wireguard_config_stdin(&mut io::stdin().lock())?
    } else {
        read_wireguard_config(path)?
    };
    config.ultra = ultra_setting();
    let probes = options.probes.then(cmux_wg::ProbeConfig::default);
    let send_buffer = options.send_buffer;
    let kind = cmux_wg::PathKind::ViaCloudRegion;
    // The timeout future must be built inside the runtime: `tokio::time::timeout`
    // registers its sleep with the current reactor at construction, and there is
    // none on this thread, so building it as `block_on`'s argument panics.
    let (net, paths) = runtime
        .block_on_erased(async move {
            let start = cmux_wg::WgNet::start_single_path(config, kind, probes, send_buffer);
            tokio::time::timeout(timeout, start).await
        })
        .map_err(|_| anyhow!("WireGuard startup timed out after {timeout:?}"))?
        .map_err(|error| {
            anyhow!(catalog().remote_client.wireguard_start_failed(&error.to_string()))
        })?;
    Ok((Arc::new(net), paths))
}

/// A wg-quick config read from stdin to EOF, bounded like the file form.
fn read_wireguard_config_stdin(reader: &mut impl Read) -> anyhow::Result<cmux_wg::WgConfig> {
    let mut bytes = Zeroizing::new(Vec::with_capacity(1024));
    let limit = u64::try_from(MAX_WIREGUARD_CONFIG_BYTES + 1).unwrap_or(u64::MAX);
    reader.take(limit).read_to_end(&mut bytes).map_err(|error| {
        anyhow!(catalog().remote_client.wireguard_config_unreadable("-", &error.to_string()))
    })?;
    if bytes.len() > MAX_WIREGUARD_CONFIG_BYTES {
        let detail = format!("more than {MAX_WIREGUARD_CONFIG_BYTES} bytes");
        return Err(anyhow!(catalog().remote_client.wireguard_config_unreadable("-", &detail)));
    }
    let text = std::str::from_utf8(&bytes).map_err(|error| {
        anyhow!(catalog().remote_client.wireguard_config_unreadable("-", &error.to_string()))
    })?;
    cmux_wg::WgConfig::parse_wg_quick(text).map_err(|error| {
        anyhow!(catalog().remote_client.wireguard_config_invalid(&error.to_string()))
    })
}

#[cfg(test)]
#[path = "remote_wg_hub_tests.rs"]
mod tests;
