use anyhow::Result;
use tracing_subscriber::EnvFilter;

const HELP: &str = "cmux-mobile-host: serve this Mac to cmux-next-ios phones.

Configuration is read from the environment; see cmux-next-ios/rust/README.md.
Required: CMUX_MOBILE_BASE_URL, CMUX_MOBILE_TEAM_ID, and CMUX_MOBILE_REFRESH_TOKEN(_FILE) or
CMUX_MOBILE_ACCESS_TOKEN(_FILE).
A dev build also sets CMUX_BUILD_SPACE=dev:<slug> (sent as X-Cmux-Build-Space; the older
CMUX_MOBILE_BUILD_SPACE still works). A malformed value stops the host at start.

With CMUX_MOBILE_LOCAL_LINK=1 hostd also serves phones on this network with no account
(port CMUX_MOBILE_LOCAL_PORT, default 7431; the ticket a phone scans is in
<state dir>/local-link/ticket); with no token set it serves only them and needs no base URL or team.

  --print-device-id   print this Mac's device id and exit
  standby --bundle-id ID [--dir DIR]
                      the standby helper the app installs as a login item when the person turns on
                      \"Let Your Phone Start cmux\": holds this Mac's standby socket with the standby
                      key from ~/Library/Application Support/cmux-mobile-standby/ID (no account
                      credentials) and starts the app hidden when a paired phone asks
  links [--state-dir DIR] [--all] [--json]
                      print each connected phone's link: transport, path (direct-lan,
                      direct-internet, direct-tailnet, turn, turn-tls, https-relay), candidate
                      types, round trip and throughput, from <state dir>/links.json (with no
                      directory: every cmux app's host under ~/Library/Application Support)

CMUX_MOBILE_CONTROL=stdio runs supervised by an app: access tokens and the acpmux
endpoint arrive as JSON lines on stdin, status events leave as JSON lines on
stdout, logs go to stderr, and the process exits when stdin ends.";

#[tokio::main]
async fn main() -> Result<()> {
    // stdout is the control stream when supervised, so logs always go to stderr.
    tracing_subscriber::fmt()
        .with_env_filter(
            EnvFilter::try_from_env("CMUX_MOBILE_LOG").unwrap_or_else(|_| EnvFilter::new("info")),
        )
        .with_writer(std::io::stderr)
        .init();
    match std::env::args().nth(1).as_deref() {
        Some("--help" | "-h") => {
            println!("{HELP}");
            return Ok(());
        }
        Some("--print-device-id") => {
            let id = match std::env::var("CMUX_MOBILE_DEVICE_ID") {
                Ok(id) if !id.trim().is_empty() => id,
                _ => cmux_mobile_host::config::persistent_device_id(
                    &cmux_mobile_host::config::default_state_dir(),
                )?,
            };
            println!("{id}");
            return Ok(());
        }
        Some("links") => {
            // Which path each connected phone's link takes, from the running host's links.json.
            let args: Vec<String> = std::env::args().skip(2).collect();
            let env_dir = std::env::var_os("CMUX_MOBILE_STATE_DIR").map(std::path::PathBuf::from);
            let root = std::env::var_os("HOME")
                .map_or_else(|| std::path::PathBuf::from("."), std::path::PathBuf::from)
                .join("Library/Application Support");
            print!("{}", cmux_mobile_host::link_board::cli(&args, env_dir, &root)?);
            return Ok(());
        }
        Some("standby") => {
            let args: Vec<String> = std::env::args().skip(2).collect();
            return cmux_mobile_host::standby_helper::main(&args).await;
        }
        Some(other) => anyhow::bail!("unknown argument {other}\n\n{HELP}"),
        None => {}
    }
    #[cfg(unix)]
    cmux_mobile_host::size_release::exit_on_sigterm();
    let supplied = cmux_mobile_host::control::enabled().then(cmux_mobile_host::control::spawn_stdin_reader);
    let standby = supplied.as_ref().map(|supplied| (supplied.standby.clone(), supplied.devices.clone()));
    let config = cmux_mobile_host::config::HostConfig::from_env(supplied)?;
    tracing::info!(device_id = config.device_id, team = config.team_id, "starting");
    // Starting cmux from a phone (`mobile.startFromPhone`): only for an app that supervises hostd.
    if let Some((wanted, devices)) = standby {
        tokio::spawn(cmux_mobile_host::standby_setup::run(
            cmux_mobile_host::standby_setup::Setup::supervised(&config),
            std::sync::Arc::new(cmux_mobile_host::auth::Tokens::new(config.tokens.clone())),
            config.build_space.clone(),
            wanted,
            devices,
        ));
    }
    // `run` returns only when retrying cannot help (the owner removed this Mac, or another
    // account owns its device id): exit with that status so a supervisor does not restart it as is.
    let stopped = cmux_mobile_host::host::run(config).await?;
    std::process::exit(stopped.exit_status())
}
