use std::env;
use std::ffi::OsString;
use std::fmt;
use std::net::{Ipv4Addr, SocketAddr, SocketAddrV4};
use std::str::FromStr;
use std::time::Duration;

use cmux_remote_protocol::{LaneToken, RelayPermission, RelayTicketClaims};

/// `127.0.0.1:8787`; a test checks that it equals the documented text.
const DEFAULT_BIND: SocketAddr = SocketAddr::V4(SocketAddrV4::new(Ipv4Addr::LOCALHOST, 8787));
const DEFAULT_LEASE_SECONDS: u64 = 30;
const DEFAULT_JOIN_TIMEOUT_SECONDS: u64 = 15;
/// A ready circuit's idle close. Above acpmux's idle kept-circuit keepalive (9 min, set under the Cloudflare
/// relay's 10 min close): at 300 s this relay closed every idle kept circuit after 5 min, and a call that rode one
/// as it closed went unanswered ("the kept circuit went silent").
const DEFAULT_IDLE_TIMEOUT_SECONDS: u64 = 660;
/// acpmux's `IDLE_KEEPALIVE` (hub_carrier_quiet.rs); the idle close must outlast it.
const KEPT_CIRCUIT_IDLE_KEEPALIVE_SECONDS: u64 = 9 * 60;
const _: () = assert!(DEFAULT_IDLE_TIMEOUT_SECONDS >= KEPT_CIRCUIT_IDLE_KEEPALIVE_SECONDS + 60);
const DEFAULT_HANDSHAKE_TIMEOUT_SECONDS: u64 = 10;
/// Off: a socket's first control message must attach it (register, connect, join).
const DEFAULT_PREATTACH_HOLD_SECONDS: u64 = 0;
const DEFAULT_CONTROL_IDLE_TIMEOUT_SECONDS: u64 = 120;
const DEFAULT_HTTP_HEADER_TIMEOUT_SECONDS: u64 = 5;
const DEFAULT_HTTP_KEEPALIVE_TIMEOUT_SECONDS: u64 = 600;
const DEFAULT_JOIN_TICKET_TTL_SECONDS: u64 = 30;
const MAXIMUM_JOIN_TICKET_TTL_SECONDS: u64 = RelayTicketClaims::MAX_LIFETIME_SECONDS;
const DEFAULT_MAX_CONTROL_BYTES: usize = 16 * 1024;
const DEFAULT_MAX_FRAME_BYTES: usize = 64 * 1024;
const DEFAULT_MAX_QUEUE_FRAMES: usize = 128;
const DEFAULT_MAX_QUEUE_BYTES: usize = 2 * 1024 * 1024;
const DEFAULT_MAX_CONNECTIONS: usize = 1024;
const DEFAULT_MAX_HTTP_CONNECTIONS: usize = 2048;
const DEFAULT_MAX_HTTP_HEADER_BYTES: usize = 16 * 1024;
const DEFAULT_MAX_SLOTS: usize = 1024;
const DEFAULT_MAX_CIRCUITS: usize = 4096;
const DEFAULT_MAX_CONTROL_SOCKETS_PER_SLOT: usize = 64;
const DEFAULT_MAX_PENDING_CIRCUITS_PER_SLOT: usize = 64;
const DEFAULT_MAX_ACTIVE_CIRCUITS_PER_SLOT: usize = 256;
const DEFAULT_MAX_ALLOCATIONS_PER_SECOND_PER_SLOT: usize = 64;
const DEFAULT_TICKET_TTL_SECONDS: u64 = RelayTicketClaims::MAX_LIFETIME_SECONDS;
const DEFAULT_TICKET_ISSUER: &str = "cmux-relay";
/// How long a Connect that asked for a wake waits for the slot's machine to register again:
/// RFD 0063 measured a resume through the platform at p90 18.4 s.
const DEFAULT_WAKE_WAIT_SECONDS: u64 = 20;

#[derive(Clone)]
pub struct RelayConfig {
    pub bind: SocketAddr,
    pub lease_duration: Duration,
    pub join_timeout: Duration,
    pub idle_timeout: Duration,
    pub handshake_timeout: Duration,
    /// How long a socket may wait unattached, answering `Ping` controls, before its first
    /// register, connect or join: a dialer's standby socket. Each wait between messages is
    /// still bounded by `handshake_timeout`. Zero (the default) turns the hold off.
    pub preattach_hold: Duration,
    pub control_idle_timeout: Duration,
    pub http_header_timeout: Duration,
    pub http_keepalive_timeout: Duration,
    pub join_ticket_ttl: Duration,
    pub max_control_bytes: usize,
    pub max_frame_bytes: usize,
    pub max_queue_frames: usize,
    pub max_queue_bytes: usize,
    pub max_connections: usize,
    pub max_http_connections: usize,
    pub max_http_header_bytes: usize,
    pub max_slots: usize,
    pub max_circuits: usize,
    pub max_control_sockets_per_slot: usize,
    pub max_pending_circuits_per_slot: usize,
    pub max_active_circuits_per_slot: usize,
    pub max_allocations_per_second_per_slot: usize,
    pub ticket_secret: Option<Vec<u8>>,
    pub ticket_issuer: String,
    pub allow_open: bool,
    /// Where the relay asks the platform to resume a paused machine (`CMUX_RELAY_WAKE_URL`,
    /// hq docs/design/autocloud-hub.md "Freestyle wake"). None, the default: the relay never
    /// asks, and a Connect to an offline slot is refused at once, as before.
    pub wake_url: Option<String>,
    /// How long a Connect that asked for a wake waits for the slot to register again.
    pub wake_wait: Duration,
}

impl Default for RelayConfig {
    fn default() -> Self {
        Self {
            bind: DEFAULT_BIND,
            lease_duration: Duration::from_secs(DEFAULT_LEASE_SECONDS),
            join_timeout: Duration::from_secs(DEFAULT_JOIN_TIMEOUT_SECONDS),
            idle_timeout: Duration::from_secs(DEFAULT_IDLE_TIMEOUT_SECONDS),
            handshake_timeout: Duration::from_secs(DEFAULT_HANDSHAKE_TIMEOUT_SECONDS),
            preattach_hold: Duration::from_secs(DEFAULT_PREATTACH_HOLD_SECONDS),
            control_idle_timeout: Duration::from_secs(DEFAULT_CONTROL_IDLE_TIMEOUT_SECONDS),
            http_header_timeout: Duration::from_secs(DEFAULT_HTTP_HEADER_TIMEOUT_SECONDS),
            http_keepalive_timeout: Duration::from_secs(DEFAULT_HTTP_KEEPALIVE_TIMEOUT_SECONDS),
            join_ticket_ttl: Duration::from_secs(DEFAULT_JOIN_TICKET_TTL_SECONDS),
            max_control_bytes: DEFAULT_MAX_CONTROL_BYTES,
            max_frame_bytes: DEFAULT_MAX_FRAME_BYTES,
            max_queue_frames: DEFAULT_MAX_QUEUE_FRAMES,
            max_queue_bytes: DEFAULT_MAX_QUEUE_BYTES,
            max_connections: DEFAULT_MAX_CONNECTIONS,
            max_http_connections: DEFAULT_MAX_HTTP_CONNECTIONS,
            max_http_header_bytes: DEFAULT_MAX_HTTP_HEADER_BYTES,
            max_slots: DEFAULT_MAX_SLOTS,
            max_circuits: DEFAULT_MAX_CIRCUITS,
            max_control_sockets_per_slot: DEFAULT_MAX_CONTROL_SOCKETS_PER_SLOT,
            max_pending_circuits_per_slot: DEFAULT_MAX_PENDING_CIRCUITS_PER_SLOT,
            max_active_circuits_per_slot: DEFAULT_MAX_ACTIVE_CIRCUITS_PER_SLOT,
            max_allocations_per_second_per_slot: DEFAULT_MAX_ALLOCATIONS_PER_SECOND_PER_SLOT,
            ticket_secret: None,
            ticket_issuer: DEFAULT_TICKET_ISSUER.into(),
            allow_open: false,
            wake_url: None,
            wake_wait: Duration::from_secs(DEFAULT_WAKE_WAIT_SECONDS),
        }
    }
}

impl RelayConfig {
    pub fn from_environment() -> Result<Self, ConfigError> {
        let mut config = Self::default();
        config.apply_environment(|name| env::var(name).ok())?;
        Ok(config)
    }

    fn apply_environment(
        &mut self,
        lookup: impl Fn(&str) -> Option<String>,
    ) -> Result<(), ConfigError> {
        if let Some(value) = lookup("CMUX_RELAY_BIND") {
            self.bind = parse_value("CMUX_RELAY_BIND", &value)?;
        }
        if let Some(value) = lookup("CMUX_RELAY_LEASE_SECONDS") {
            self.lease_duration = parse_duration("CMUX_RELAY_LEASE_SECONDS", &value)?;
        }
        if let Some(value) = lookup("CMUX_RELAY_JOIN_TIMEOUT_SECONDS") {
            self.join_timeout = parse_duration("CMUX_RELAY_JOIN_TIMEOUT_SECONDS", &value)?;
        }
        if let Some(value) = lookup("CMUX_RELAY_IDLE_TIMEOUT_SECONDS") {
            self.idle_timeout = parse_duration("CMUX_RELAY_IDLE_TIMEOUT_SECONDS", &value)?;
        }
        if let Some(value) = lookup("CMUX_RELAY_HANDSHAKE_TIMEOUT_SECONDS") {
            self.handshake_timeout =
                parse_duration("CMUX_RELAY_HANDSHAKE_TIMEOUT_SECONDS", &value)?;
        }
        if let Some(value) = lookup("CMUX_RELAY_PREATTACH_HOLD_SECONDS") {
            self.preattach_hold = parse_duration("CMUX_RELAY_PREATTACH_HOLD_SECONDS", &value)?;
        }
        if let Some(value) = lookup("CMUX_RELAY_CONTROL_IDLE_TIMEOUT_SECONDS") {
            self.control_idle_timeout =
                parse_duration("CMUX_RELAY_CONTROL_IDLE_TIMEOUT_SECONDS", &value)?;
        }
        if let Some(value) = lookup("CMUX_RELAY_HTTP_HEADER_TIMEOUT_SECONDS") {
            self.http_header_timeout =
                parse_duration("CMUX_RELAY_HTTP_HEADER_TIMEOUT_SECONDS", &value)?;
        }
        if let Some(value) = lookup("CMUX_RELAY_HTTP_KEEPALIVE_TIMEOUT_SECONDS") {
            self.http_keepalive_timeout =
                parse_duration("CMUX_RELAY_HTTP_KEEPALIVE_TIMEOUT_SECONDS", &value)?;
        }
        if let Some(value) = lookup("CMUX_RELAY_JOIN_TICKET_TTL_SECONDS") {
            self.join_ticket_ttl = parse_duration("CMUX_RELAY_JOIN_TICKET_TTL_SECONDS", &value)?;
        }
        if let Some(value) = lookup("CMUX_RELAY_MAX_CONTROL_BYTES") {
            self.max_control_bytes = parse_value("CMUX_RELAY_MAX_CONTROL_BYTES", &value)?;
        }
        if let Some(value) = lookup("CMUX_RELAY_MAX_FRAME_BYTES") {
            self.max_frame_bytes = parse_value("CMUX_RELAY_MAX_FRAME_BYTES", &value)?;
        }
        if let Some(value) = lookup("CMUX_RELAY_MAX_QUEUE_FRAMES") {
            self.max_queue_frames = parse_value("CMUX_RELAY_MAX_QUEUE_FRAMES", &value)?;
        }
        if let Some(value) = lookup("CMUX_RELAY_MAX_QUEUE_BYTES") {
            self.max_queue_bytes = parse_value("CMUX_RELAY_MAX_QUEUE_BYTES", &value)?;
        }
        if let Some(value) = lookup("CMUX_RELAY_MAX_CONNECTIONS") {
            self.max_connections = parse_value("CMUX_RELAY_MAX_CONNECTIONS", &value)?;
        }
        if let Some(value) = lookup("CMUX_RELAY_MAX_HTTP_CONNECTIONS") {
            self.max_http_connections = parse_value("CMUX_RELAY_MAX_HTTP_CONNECTIONS", &value)?;
        }
        if let Some(value) = lookup("CMUX_RELAY_MAX_HTTP_HEADER_BYTES") {
            self.max_http_header_bytes = parse_value("CMUX_RELAY_MAX_HTTP_HEADER_BYTES", &value)?;
        }
        if let Some(value) = lookup("CMUX_RELAY_MAX_SLOTS") {
            self.max_slots = parse_value("CMUX_RELAY_MAX_SLOTS", &value)?;
        }
        if let Some(value) = lookup("CMUX_RELAY_MAX_CIRCUITS") {
            self.max_circuits = parse_value("CMUX_RELAY_MAX_CIRCUITS", &value)?;
        }
        if let Some(value) = lookup("CMUX_RELAY_MAX_CONTROL_SOCKETS_PER_SLOT") {
            self.max_control_sockets_per_slot =
                parse_value("CMUX_RELAY_MAX_CONTROL_SOCKETS_PER_SLOT", &value)?;
        }
        if let Some(value) = lookup("CMUX_RELAY_MAX_PENDING_CIRCUITS_PER_SLOT") {
            self.max_pending_circuits_per_slot =
                parse_value("CMUX_RELAY_MAX_PENDING_CIRCUITS_PER_SLOT", &value)?;
        }
        if let Some(value) = lookup("CMUX_RELAY_MAX_ACTIVE_CIRCUITS_PER_SLOT") {
            self.max_active_circuits_per_slot =
                parse_value("CMUX_RELAY_MAX_ACTIVE_CIRCUITS_PER_SLOT", &value)?;
        }
        if let Some(value) = lookup("CMUX_RELAY_MAX_ALLOCATIONS_PER_SECOND_PER_SLOT") {
            self.max_allocations_per_second_per_slot =
                parse_value("CMUX_RELAY_MAX_ALLOCATIONS_PER_SECOND_PER_SLOT", &value)?;
        }
        if let Some(value) = lookup("CMUX_RELAY_HMAC_SECRET") {
            self.ticket_secret = Some(value.into_bytes());
        }
        if let Some(value) = lookup("CMUX_RELAY_ISSUER") {
            self.ticket_issuer = value;
        }
        if let Some(value) = lookup("CMUX_RELAY_ALLOW_OPEN") {
            self.allow_open = parse_bool("CMUX_RELAY_ALLOW_OPEN", &value)?;
        }
        if let Some(value) = lookup("CMUX_RELAY_WAKE_URL") {
            self.wake_url = (!value.trim().is_empty()).then(|| value.trim().to_owned());
        }
        if let Some(value) = lookup("CMUX_RELAY_WAKE_WAIT_SECONDS") {
            self.wake_wait = parse_duration("CMUX_RELAY_WAKE_WAIT_SECONDS", &value)?;
        }
        Ok(())
    }

    pub fn validate(&self) -> Result<(), ConfigError> {
        if self.lease_duration.is_zero()
            || self.join_timeout.is_zero()
            || self.idle_timeout.is_zero()
            || self.handshake_timeout.is_zero()
            || self.control_idle_timeout.is_zero()
            || self.http_header_timeout.is_zero()
            || self.http_keepalive_timeout.is_zero()
            || self.join_ticket_ttl.is_zero()
        {
            return Err(ConfigError::new("relay durations must be greater than zero"));
        }
        if self.join_ticket_ttl.as_secs() > MAXIMUM_JOIN_TICKET_TTL_SECONDS {
            return Err(ConfigError::new(format!(
                "relay join ticket TTL cannot exceed {MAXIMUM_JOIN_TICKET_TTL_SECONDS} seconds"
            )));
        }
        if self.join_timeout > self.join_ticket_ttl {
            return Err(ConfigError::new("relay join timeout cannot exceed the join ticket TTL"));
        }
        if self.lease_duration.as_secs() > u64::from(u32::MAX) {
            return Err(ConfigError::new("relay lease does not fit the wire protocol"));
        }
        if self.max_control_bytes == 0
            || self.max_frame_bytes == 0
            || self.max_http_header_bytes == 0
        {
            return Err(ConfigError::new("relay message limits must be greater than zero"));
        }
        if self.max_queue_frames == 0 {
            return Err(ConfigError::new("relay queue must hold at least one frame"));
        }
        if self.max_queue_frames > tokio::sync::Semaphore::MAX_PERMITS
            || self.max_http_connections > tokio::sync::Semaphore::MAX_PERMITS
        {
            return Err(ConfigError::new(
                "relay queue and HTTP connection limits exceed Tokio's maximum",
            ));
        }
        if self.max_connections == 0
            || self.max_http_connections == 0
            || self.max_slots == 0
            || self.max_circuits == 0
            || self.max_control_sockets_per_slot == 0
            || self.max_pending_circuits_per_slot == 0
            || self.max_active_circuits_per_slot == 0
            || self.max_allocations_per_second_per_slot == 0
        {
            return Err(ConfigError::new("relay resource limits must be greater than zero"));
        }
        if self.max_queue_bytes < self.max_frame_bytes {
            return Err(ConfigError::new(
                "relay queue byte limit must be at least the frame byte limit",
            ));
        }
        if self.ticket_secret.as_ref().is_some_and(|secret| secret.len() < 32) {
            return Err(ConfigError::new("CMUX_RELAY_HMAC_SECRET must contain at least 32 bytes"));
        }
        if self.ticket_issuer.is_empty()
            || self.ticket_issuer.len() > 256
            || self.ticket_issuer.contains('\n')
            || self.ticket_issuer.contains('\r')
        {
            return Err(ConfigError::new(
                "CMUX_RELAY_ISSUER must contain 1 to 256 bytes without newline",
            ));
        }
        // Open mode admits any non-empty provider ticket: any process that
        // reaches the port could register or connect to any slot, also on
        // loopback. It needs an explicit opt-in.
        if self.ticket_secret.is_none() && !self.allow_open {
            return Err(ConfigError::new(
                "refusing an open relay; configure CMUX_RELAY_HMAC_SECRET or pass --allow-open (development only)",
            ));
        }
        // The wake request is signed with the relay's own ticket key, so the platform knows which
        // placed relay asks; an open relay has no key to sign with.
        if let Some(url) = &self.wake_url {
            if !url.starts_with("https://") && !url.starts_with("http://127.0.0.1") {
                return Err(ConfigError::new(
                    "CMUX_RELAY_WAKE_URL must be an https:// URL (or http://127.0.0.1 in tests)",
                ));
            }
            if self.ticket_secret.is_none() {
                return Err(ConfigError::new(
                    "CMUX_RELAY_WAKE_URL needs CMUX_RELAY_HMAC_SECRET: the wake request is signed with it",
                ));
            }
            if self.wake_wait.is_zero() || self.wake_wait > Duration::from_secs(120) {
                return Err(ConfigError::new("CMUX_RELAY_WAKE_WAIT_SECONDS must be 1 to 120"));
            }
        }
        Ok(())
    }
}

#[derive(Clone)]
pub enum RelayCommand {
    Serve(Box<RelayConfig>),
    Ticket {
        secret: Vec<u8>,
        issuer: String,
        permission: RelayPermission,
        slot: String,
        lane: Option<LaneToken>,
        generation: Option<u64>,
        ttl: Duration,
    },
    Help,
    Version,
}

impl RelayCommand {
    pub fn from_process() -> Result<Self, ConfigError> {
        let arguments = env::args_os().skip(1).collect::<Vec<_>>();
        if let Some(command) = informational_command(&arguments) {
            return Ok(command);
        }
        let config = RelayConfig::from_environment()?;
        Self::parse(config, arguments)
    }

    pub fn parse(
        mut config: RelayConfig,
        arguments: impl IntoIterator<Item = OsString>,
    ) -> Result<Self, ConfigError> {
        let mut args = arguments.into_iter().peekable();
        let mut command = "serve".to_owned();
        if let Some(first) =
            args.next_if(|value| value.to_str().is_some_and(|first| !first.starts_with('-')))
        {
            command = first.to_string_lossy().into_owned();
        }

        if command == "help" {
            return Ok(Self::Help);
        }
        if command == "version" {
            return Ok(Self::Version);
        }
        if command == "ticket" {
            return Self::parse_ticket(config, args);
        }
        if command != "serve" {
            return Err(ConfigError::new(format!("unknown command {command:?}")));
        }

        while let Some(argument) = args.next() {
            let argument = argument.to_string_lossy();
            match argument.as_ref() {
                "-h" | "--help" => return Ok(Self::Help),
                "-V" | "--version" => return Ok(Self::Version),
                "--allow-open" => config.allow_open = true,
                "--bind" => config.bind = parse_next("--bind", &mut args)?,
                "--lease-seconds" => {
                    config.lease_duration =
                        Duration::from_secs(parse_next("--lease-seconds", &mut args)?);
                }
                "--join-timeout-seconds" => {
                    config.join_timeout =
                        Duration::from_secs(parse_next("--join-timeout-seconds", &mut args)?);
                }
                "--idle-timeout-seconds" => {
                    config.idle_timeout =
                        Duration::from_secs(parse_next("--idle-timeout-seconds", &mut args)?);
                }
                "--handshake-timeout-seconds" => {
                    config.handshake_timeout =
                        Duration::from_secs(parse_next("--handshake-timeout-seconds", &mut args)?);
                }
                "--control-idle-timeout-seconds" => {
                    config.control_idle_timeout = Duration::from_secs(parse_next(
                        "--control-idle-timeout-seconds",
                        &mut args,
                    )?);
                }
                "--http-header-timeout-seconds" => {
                    config.http_header_timeout = Duration::from_secs(parse_next(
                        "--http-header-timeout-seconds",
                        &mut args,
                    )?);
                }
                "--http-keepalive-timeout-seconds" => {
                    config.http_keepalive_timeout = Duration::from_secs(parse_next(
                        "--http-keepalive-timeout-seconds",
                        &mut args,
                    )?);
                }
                "--join-ticket-ttl-seconds" => {
                    config.join_ticket_ttl =
                        Duration::from_secs(parse_next("--join-ticket-ttl-seconds", &mut args)?);
                }
                "--max-control-bytes" => {
                    config.max_control_bytes = parse_next("--max-control-bytes", &mut args)?;
                }
                "--max-frame-bytes" => {
                    config.max_frame_bytes = parse_next("--max-frame-bytes", &mut args)?;
                }
                "--max-queue-frames" => {
                    config.max_queue_frames = parse_next("--max-queue-frames", &mut args)?;
                }
                "--max-queue-bytes" => {
                    config.max_queue_bytes = parse_next("--max-queue-bytes", &mut args)?;
                }
                "--max-connections" => {
                    config.max_connections = parse_next("--max-connections", &mut args)?;
                }
                "--max-http-connections" => {
                    config.max_http_connections = parse_next("--max-http-connections", &mut args)?;
                }
                "--max-http-header-bytes" => {
                    config.max_http_header_bytes =
                        parse_next("--max-http-header-bytes", &mut args)?;
                }
                "--max-slots" => {
                    config.max_slots = parse_next("--max-slots", &mut args)?;
                }
                "--max-circuits" => {
                    config.max_circuits = parse_next("--max-circuits", &mut args)?;
                }
                "--max-control-sockets-per-slot" => {
                    config.max_control_sockets_per_slot =
                        parse_next("--max-control-sockets-per-slot", &mut args)?;
                }
                "--max-pending-circuits-per-slot" => {
                    config.max_pending_circuits_per_slot =
                        parse_next("--max-pending-circuits-per-slot", &mut args)?;
                }
                "--max-active-circuits-per-slot" => {
                    config.max_active_circuits_per_slot =
                        parse_next("--max-active-circuits-per-slot", &mut args)?;
                }
                "--max-allocations-per-second-per-slot" => {
                    config.max_allocations_per_second_per_slot =
                        parse_next("--max-allocations-per-second-per-slot", &mut args)?;
                }
                "--issuer" => {
                    config.ticket_issuer = parse_next_string("--issuer", &mut args)?;
                }
                other => return Err(ConfigError::new(format!("unknown option {other:?}"))),
            }
        }
        config.validate()?;
        Ok(Self::Serve(Box::new(config)))
    }

    fn parse_ticket(
        config: RelayConfig,
        mut args: impl Iterator<Item = OsString>,
    ) -> Result<Self, ConfigError> {
        let mut permission = None;
        let mut slot = None;
        let mut lane = None;
        let mut generation = None;
        let mut ttl = Duration::from_secs(DEFAULT_TICKET_TTL_SECONDS);
        let secret = config.ticket_secret;
        while let Some(argument) = args.next() {
            let argument = argument.to_string_lossy();
            match argument.as_ref() {
                "-h" | "--help" => return Ok(Self::Help),
                "-V" | "--version" => return Ok(Self::Version),
                "--permission" => {
                    let value = parse_next_string("--permission", &mut args)?;
                    permission = Some(match value.as_str() {
                        "register" => RelayPermission::Register,
                        "connect" => RelayPermission::Connect,
                        _ => {
                            return Err(ConfigError::new(
                                "--permission must be register or connect",
                            ));
                        }
                    });
                }
                "--slot" => slot = Some(parse_next_string("--slot", &mut args)?),
                "--lane" => {
                    lane = Some(LaneToken(parse_next_string("--lane", &mut args)?));
                }
                "--generation" => {
                    generation = Some(parse_next("--generation", &mut args)?);
                }
                "--ttl-seconds" => {
                    ttl = Duration::from_secs(parse_next("--ttl-seconds", &mut args)?);
                }
                other => return Err(ConfigError::new(format!("unknown ticket option {other:?}"))),
            }
        }
        let secret = secret
            .ok_or_else(|| ConfigError::new("ticket generation requires CMUX_RELAY_HMAC_SECRET"))?;
        if secret.len() < 32 {
            return Err(ConfigError::new("HMAC ticket secret must contain at least 32 bytes"));
        }
        let permission = permission
            .ok_or_else(|| ConfigError::new("ticket generation requires --permission"))?;
        let slot = slot.ok_or_else(|| ConfigError::new("ticket generation requires --slot"))?;
        if slot.is_empty() || slot.len() > 256 {
            return Err(ConfigError::new("ticket slot must contain 1 to 256 bytes"));
        }
        if ttl.is_zero() {
            return Err(ConfigError::new("ticket TTL must be greater than zero"));
        }
        if ttl.as_secs() > RelayTicketClaims::MAX_LIFETIME_SECONDS {
            return Err(ConfigError::new(format!(
                "ticket TTL cannot exceed {} seconds",
                RelayTicketClaims::MAX_LIFETIME_SECONDS
            )));
        }
        if permission == RelayPermission::Register && (lane.is_some() || generation.is_some()) {
            return Err(ConfigError::new("register tickets cannot bind a lane or generation"));
        }
        Ok(Self::Ticket {
            secret,
            issuer: config.ticket_issuer,
            permission,
            slot,
            lane,
            generation,
            ttl,
        })
    }

    pub const fn help() -> &'static str {
        "cmux-relay [serve] [OPTIONS]\n\
         cmux-relay ticket --permission register|connect --slot SLOT [OPTIONS]\n\n\
         Global options: -h, --help, -V, --version.\n\n\
         Serve options:\n\
           --bind ADDR                       Bind address (CMUX_RELAY_BIND)\n\
           --lease-seconds N                 Daemon control lease\n\
           --join-timeout-seconds N          Pending circuit timeout\n\
           --idle-timeout-seconds N          Paired circuit idle timeout\n\
           --handshake-timeout-seconds N     First control message timeout\n\
           --control-idle-timeout-seconds N  Authenticated control socket idle timeout\n\
           --http-header-timeout-seconds N   Complete HTTP header deadline\n\
           --http-keepalive-timeout-seconds N  Raw socket idle deadline after HTTP headers\n\
           --join-ticket-ttl-seconds N       Minted join ticket TTL (maximum 300)\n\
           --max-control-bytes N             Maximum JSON control bytes\n\
           --max-frame-bytes N               Maximum opaque binary frame bytes\n\
           --max-queue-frames N              Per-socket queued message limit\n\
           --max-queue-bytes N               Per-socket queued binary byte limit\n\
           --max-connections N               Concurrent WebSocket limit\n\
           --max-http-connections N          Concurrent raw TCP/HTTP limit\n\
           --max-http-header-bytes N          Maximum initial HTTP header bytes\n\
           --max-slots N                     Registered daemon slot limit\n\
           --max-circuits N                  Pending and paired circuit limit\n\
           --max-control-sockets-per-slot N   Daemon and client control sockets per slot\n\
           --max-pending-circuits-per-slot N  Pending circuits per slot\n\
           --max-active-circuits-per-slot N   Paired circuits per slot\n\
           --max-allocations-per-second-per-slot N  Sliding one-second allocation limit\n\
           --issuer NAME                     HMAC ticket issuer (CMUX_RELAY_ISSUER)\n\
           --allow-open                      Permit an unauthenticated relay (development only)\n\n\
         Ticket options: --lane TOKEN, --generation N, --ttl-seconds N (maximum 300).\n\
         Set CMUX_RELAY_HMAC_SECRET to validate provider tickets and mint join tickets.\n\
         Endpoints: /healthz, /v1/relay, and /ws\n"
    }
}

fn informational_command(arguments: &[OsString]) -> Option<RelayCommand> {
    let help = arguments.iter().any(|argument| matches!(argument.to_str(), Some("-h" | "--help")))
        || matches!(arguments.first().and_then(|argument| argument.to_str()), Some("help"));
    if help {
        return Some(RelayCommand::Help);
    }
    let version =
        arguments.iter().any(|argument| matches!(argument.to_str(), Some("-V" | "--version")))
            || matches!(arguments.first().and_then(|argument| argument.to_str()), Some("version"));
    version.then_some(RelayCommand::Version)
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ConfigError {
    message: String,
}

impl ConfigError {
    fn new(message: impl Into<String>) -> Self {
        Self { message: message.into() }
    }
}

impl fmt::Display for ConfigError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str(&self.message)
    }
}

impl std::error::Error for ConfigError {}

fn parse_duration(name: &str, value: &str) -> Result<Duration, ConfigError> {
    Ok(Duration::from_secs(parse_value(name, value)?))
}

fn parse_bool(name: &str, value: &str) -> Result<bool, ConfigError> {
    match value {
        "1" | "true" | "yes" => Ok(true),
        "0" | "false" | "no" => Ok(false),
        _ => Err(ConfigError::new(format!("{name} must be true, false, 1, 0, yes, or no"))),
    }
}

fn parse_value<T>(name: &str, value: &str) -> Result<T, ConfigError>
where
    T: FromStr,
    T::Err: fmt::Display,
{
    value.parse().map_err(|error| ConfigError::new(format!("invalid {name}: {error}")))
}

fn parse_next<T>(option: &str, args: &mut impl Iterator<Item = OsString>) -> Result<T, ConfigError>
where
    T: FromStr,
    T::Err: fmt::Display,
{
    let value = parse_next_string(option, args)?;
    parse_value(option, &value)
}

fn parse_next_string(
    option: &str,
    args: &mut impl Iterator<Item = OsString>,
) -> Result<String, ConfigError> {
    args.next()
        .map(|value| value.to_string_lossy().into_owned())
        .ok_or_else(|| ConfigError::new(format!("{option} requires a value")))
}
