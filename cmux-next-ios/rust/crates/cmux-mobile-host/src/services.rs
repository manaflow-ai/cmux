//! Link services (PROTOCOL.md "Services"). Default deny: a service not
//! listed here is closed with `unknown_service`.

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::Arc;

use bytes::Bytes;
use cmux_mobile_link::link::{ChannelReceiver, ChannelSender};
use cmux_mobile_link::{ChannelEvent, IncomingChannel};
use futures_util::{SinkExt, StreamExt};
use serde_json::Value;
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::net::UnixStream;
use tokio::sync::mpsc;
use tokio::time::{Duration, timeout};
use tokio_tungstenite::tungstenite::Message;
use tokio_tungstenite::tungstenite::client::IntoClientRequest;

use crate::chief_policy::ChiefPolicy;
use crate::cloud_acp::{Adapter as CloudAcpAdapter, Effects as CloudAcpEffects};
use crate::config::{AcpmuxTarget, ServiceConfig};
use crate::control;
use crate::lane_mark::{Lane, LaneGuard, mark_remote};
pub use crate::lane_mark::{PHONE_LANE_CAPABILITY, REMOTE_MARK_ID};
use crate::policy::{DaemonPolicy, MAXIMUM_LINE_BYTES, Verdict};

/// Who opened the channel.
#[derive(Debug, Clone)]
pub struct Peer {
    pub device_id: String,
    /// The link session (a UUID): one `upload` folder per session.
    pub session_id: String,
    /// The link's media lane (browser video as RTP: a WebRTC track or UDP
    /// inside the WireGuard tunnel), if the
    /// phone and this Mac negotiated one.
    pub video: Option<cmux_mobile_link::media::VideoOut>,
    pub session_exposure: Option<tokio::sync::watch::Receiver<crate::control::SessionExposure>>,
}

/// Serve one incoming channel to completion. With pairing on, only `auth`
/// is served until the link's phone proved keys the Mac approved; a channel
/// opened after `auth` waits for it.
pub async fn serve(
    config: Arc<ServiceConfig>,
    peer: Peer,
    link: Arc<crate::pairing::LinkAuth>,
    incoming: IncomingChannel,
) {
    let IncomingChannel { service, args, lane, channel } = incoming;
    let (mut sender, mut receiver) = channel.split();
    // Every payload byte of the channel counts toward its kind (traffic.rs).
    let meter = crate::traffic::TRAFFIC.meter(crate::traffic::Kind::of_service(&service, &args));
    sender.count_into(Arc::clone(&meter));
    receiver.count_into(meter);
    tracing::info!(
        service,
        channel = sender.id(),
        ?lane,
        own_stream = sender.on_own_stream(),
        peer = peer.device_id,
        "channel opened"
    );
    crate::timeline::Event::new("channel", "open")
        .phone(&peer.device_id)
        .id("service", crate::traffic::Kind::of_service(&service, &args).name())
        .id("op", &service)
        .code("lane", if format!("{lane:?}").eq_ignore_ascii_case("input") { "input" } else { "bulk" })
        .flag("own_stream", sender.on_input_stream())
        .num("channel", u64::from(sender.id()))
        .emit();
    let gate = if config.pairing.is_none() || service == "auth" {
        crate::pairing::Gate::Paired
    } else {
        link.gate().await
    };
    // A machine (not a phone) opens only what the person granted it on this Mac,
    // read again at every open so a removed or narrowed peer loses it at once.
    let machine_grants = if service == "auth" || gate != crate::pairing::Gate::Paired {
        None
    } else {
        machine_grants(&config, &peer, &link)
    };
    if let Some(grants) = &machine_grants {
        let decision = match grants {
            Ok(grants) => crate::peer::allows(grants, &service),
            Err(code) => Err(*code),
        };
        if let Some(pairing) = config.pairing.as_ref() {
            let kind = link.peer().map(|(kind, _)| kind.as_str()).unwrap_or("mac");
            pairing.activity.record(crate::activity::Entry {
                at_ms: crate::activity::now_ms(),
                peer: peer.device_id.clone(),
                kind,
                direction: "in",
                service: service.clone(),
                decision: decision.err().unwrap_or("allowed").to_owned(),
                target: None,
            });
        }
        if let Err(code) = decision {
            let reason = match code {
                "revoked" => "this Mac no longer allows that machine".to_owned(),
                "not_offered" => format!("{service} is not offered to machines"),
                _ => format!("this Mac has not allowed that machine to use {service}"),
            };
            tracing::info!(service, code, peer = peer.device_id, "machine channel refused");
            sender.close(code, &reason).await;
            return;
        }
    }
    // A machine peer (another of the person's Macs or Linux machines) keeps the rules a phone
    // had before T45 on every lane it was granted; a phone has this Mac's own rights (T45, Aziz,
    // 2026-12-06: "remove every single thing that blocks the phone from doing something on the
    // mac").
    let machine = machine_grants.is_some();
    let result = match service.as_str() {
        "auth" => crate::pairing::serve(
            config.pairing.as_ref(),
            &peer.device_id,
            &link,
            &args,
            &sender,
            &mut receiver,
        )
        .await
        .map_err(|(code, reason)| Refusal::new(code, reason)),
        _ if gate == crate::pairing::Gate::Busy => {
            Err(Refusal::new("busy", "too many channels wait for this iPhone's pairing"))
        }
        _ if gate != crate::pairing::Gate::Paired => {
            Err(Refusal::new("unpaired", "pair this iPhone with the Mac first (auth)"))
        }
        "echo" => echo(&sender, receiver).await,
        "daemon" => daemon(&config, &peer, machine, &args, &sender, receiver).await,
        "chief" => chief(&config, &peer, machine, &args, &sender, receiver).await,
        "acpmux" => acpmux(&config, &peer, machine, &args, &sender, receiver).await,
        "cloud-directory" => cloud_directory(&sender, &args).await,
        "cloud-acpmux" => cloud_acpmux(&sender, receiver, &args).await,
        // A phone reads any file the Mac app can, unless the person turned Let iPhones Browse
        // Folders off on this Mac; a machine peer reads the shared folders only.
        "file" | "file-preview" => {
            let whole_mac = !machine && crate::folders::enabled();
            file(&config, &args, &sender, service == "file-preview", !machine, whole_mac).await
        }
        "upload" | "upload-resume" => {
            let resumable = service == "upload-resume";
            crate::upload::serve(&config, &peer, machine, resumable, &args, &sender, receiver).await
        }
        "version" => version(&config, &sender).await,
        "machine" => {
            let grants = machine_grants.and_then(Result::ok).unwrap_or_default();
            let name = std::env::var("CMUX_MOBILE_DEVICE_NAME").unwrap_or_else(|_| crate::config::hostname());
            crate::machine::serve(&sender, &name, &grants).await
        }
        "needs-you" => crate::needs_you::serve(&sender, receiver).await,
        "appearance" => crate::appearance::serve(&sender, receiver).await,
        "appearance-wallpaper" => crate::appearance::serve_wallpaper(&sender, &args).await,
        "browser" => {
            crate::browser::serve(&config.browser, &*config, &peer, machine, &args, &sender, receiver).await
        }
        "surface" => {
            crate::surface::serve(&config.surface, &*config, &peer, machine, &args, &sender, receiver).await
        }
        "localhost" => crate::localhost::serve(&args, &sender, receiver).await,
        // The Mac's folders, to a phone the person allowed on it (folders.rs).
        "folders" => {
            let identity = link.peer().map(|(_, key)| key);
            let asker = crate::folders::Asker { phone: &peer.device_id, identity_key: identity.as_deref() };
            crate::folders::serve(asker, &args, &sender).await
        }
        // A browser tab's sign-ins for its own site, on the person's action (site_data.rs).
        "site-data" => {
            let (socket, query) = (config.daemon_socket(), crate::site_data::tabs_query());
            let tabs = daemon_query(&socket, query.as_bytes(), "cmux-mobile-site-data");
            crate::site_data::serve(tabs, &args, &control::emit, &sender).await
        }
        _ => Err(Refusal::new("unknown_service", format!("no service {service}"))),
    };
    match result {
        Ok(()) => sender.close("eof", "").await,
        Err(refusal) => {
            tracing::info!(
                service,
                code = refusal.code,
                reason = refusal.reason,
                "channel refused or failed"
            );
            sender.close(refusal.code, &refusal.reason).await;
        }
    }
}

/// For a link whose `auth` was a machine's: the grants the app gives it now,
/// or `Err("revoked")` when the app no longer lists it. `None` for a phone, or
/// an unsupervised hostd.
fn machine_grants(
    config: &ServiceConfig,
    peer: &Peer,
    link: &crate::pairing::LinkAuth,
) -> Option<Result<Vec<crate::peer::Grant>, &'static str>> {
    let pairing = config.pairing.as_ref()?;
    let (kind, identity_key) = link.peer()?;
    if !kind.is_machine() {
        return None;
    }
    let trust = pairing.trust.borrow();
    Some(
        trust
            .as_ref()
            .and_then(|trust| trust.machine(&peer.device_id, &identity_key))
            .filter(|device| device.kind == kind)
            .map(|device| device.grants.clone())
            .ok_or("revoked"),
    )
}

/// Closes `incoming` at once with `code` (the accept loop's own refusals).
pub async fn refuse(incoming: IncomingChannel, code: &'static str, reason: &str) {
    let (sender, _receiver) = incoming.channel.split();
    tracing::info!(service = incoming.service, code, reason, "channel refused");
    sender.close(code, reason).await;
}

#[derive(Debug)]
pub struct Refusal {
    pub code: &'static str,
    pub reason: String,
}

impl Refusal {
    pub(crate) fn new(code: &'static str, reason: impl Into<String>) -> Self {
        Self { code, reason: reason.into() }
    }
}

/// What the Mac side runs, so a phone can tell an outdated Mac (whose
/// hostd refuses this service with `unknown_service`) and say so.
pub const LINK_PROTOCOL: u32 = 2;

/// The largest message the daemon's acpmux WebSocket sends or takes (acpmux `server/mod.rs`
/// `WS_MAX_MESSAGE_BYTES`).
const ACPMUX_MAX_MESSAGE_BYTES: usize = 64 << 20;

/// The `version` service's `capabilities` (PROTOCOL.md "Services").
/// `localhost-forward-v1`: the `localhost` service (a phone's native browser tab
/// reaches a port on this Mac's loopback).
/// `needs-you-v1`: the `needs-you` service (the Mac app's own open Feed requests, `needs_you.rs`).
/// `appearance-v1`: the `appearance` and `appearance-wallpaper` services (the Mac's theme and
/// wallpaper, `appearance.rs`).
/// `daemon-deflate-stream-v1`: a `daemon` channel opened with `compression: "deflate-stream"`
/// gets its lines as one deflate stream (cmux-mobile-link `stream_deflate.rs`). A phone asks
/// only a host that lists it, so it never has to tell a frame from a line of an older host.
/// `zstd-stream-v2`: an `acpmux` channel whose `args.compressions` lists it gets every message
/// through one zstd stream (cmux-mobile-link `stream_zstd.rs`, `acpmux_framing.rs`). The phone
/// asks without waiting for this list: the channel's first byte says what the Mac chose.
pub const CAPABILITIES: [&str; 9] = [
    "removal-v1",
    "file-preview-v1",
    "localhost-forward-v1",
    "cloud-directory-v1",
    "cloud-acpmux-v1",
    "needs-you-v1",
    "appearance-v1",
    DAEMON_DEFLATE_STREAM,
    cmux_mobile_link::stream_zstd::NAME,
];
/// In [`CAPABILITIES`]: the host frames a `daemon` channel that asks as one deflate stream.
pub const DAEMON_DEFLATE_STREAM: &str = "daemon-deflate-stream-v1";
/// Added to [`CAPABILITIES`] when this Mac can stream browser tabs (`browser`).
pub const BROWSER_STREAM: &str = "browser-stream-v1";
/// With [`BROWSER_STREAM`]: `browser {"video": "track"}` carries the page's
/// video on the link's media lane when the link has one.
pub const BROWSER_VIDEO_TRACK: &str = "browser-video-track-v1";
/// With [`BROWSER_STREAM`]: `browser {"preview": true}` is a preview host, which stops no
/// other host and is stopped with its channel (browser.rs).
pub const BROWSER_PREVIEW: &str = "browser-preview-v1";
/// Added when this Mac streams its phone tabs' simulators (`surface`), with
/// `video: "track"` as for browser tabs.
pub const SURFACE_STREAM: &str = "surface-stream-v1";
/// Added with [`SURFACE_STREAM`]: `surface` also streams the owner's own Cloud
/// machine desktop, view only (`c~<machine_id>~<team_id>`, `surface.rs`).
pub const CLOUD_DESKTOP: &str = "cloud-desktop-v1";

/// What this host does that a phone may rely on.
pub fn capabilities(config: &ServiceConfig) -> Vec<&'static str> {
    let mut out = CAPABILITIES.to_vec();
    if config.browser.available() {
        out.push(BROWSER_STREAM);
        out.push(BROWSER_VIDEO_TRACK);
        out.push(BROWSER_PREVIEW);
    }
    if config.surface.streams_simulators() {
        out.push(SURFACE_STREAM);
    }
    if config.surface.available() {
        out.push(CLOUD_DESKTOP);
    }
    // `site-data-switch-v1` once the app reported the person's switch, and
    // `site-data-handoff-v1` while it is on (site_data.rs).
    out.extend_from_slice(crate::site_data::capabilities());
    // `folders-switch-v1` once the app reported Let iPhones Browse Folders, and
    // `folders-v1` while it is on (folders.rs).
    out.extend_from_slice(crate::folders::capabilities());
    out
}

async fn version(config: &ServiceConfig, sender: &ChannelSender) -> Result<(), Refusal> {
    let reply = serde_json::json!({
        "hostd": env!("CARGO_PKG_VERSION"),
        // 2: control frames ahead of data, any frame counts as life, the
        // reader never stalls on one full channel, the `version` service.
        "link": LINK_PROTOCOL,
        // What this host does that a phone may rely on. `removal-v1`: once its owner
        // removes this Mac (4002 `removed`) it stays off until allowed again on the Mac.
        // `browser-stream-v1`: it streams browser tabs (`browser`).
        "capabilities": capabilities(config),
    });
    let _ = sender.send(Bytes::from(reply.to_string())).await;
    Ok(())
}

/// Whether `value` is a Cloud machine or team id as the phone may name one
/// (never `~`, the `surface` Cloud desktop key's separator).
pub(crate) fn valid_cloud_id(value: &str) -> bool {
    !value.is_empty()
        && value.len() <= 160
        && value.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_' || b == b'.')
}

fn cloud_id(value: Option<&Value>, name: &str) -> Result<String, Refusal> {
    let Some(value) = value.and_then(Value::as_str) else {
        return Err(Refusal::new("bad_request", format!("{name} is required")));
    };
    let value = value.trim();
    if !valid_cloud_id(value) {
        return Err(Refusal::new("bad_request", format!("invalid {name}")));
    }
    Ok(value.to_owned())
}

/// The one link the app lists for `machine_id` in `team_id`, when this account
/// owns it; `forbidden` for none, several, or a machine it does not own.
pub(crate) fn owned_cloud_link(
    links: Vec<control::CloudLink>,
    machine_id: &str,
    team_id: &str,
) -> Result<control::CloudLink, Refusal> {
    let mut matches = links
        .into_iter()
        .filter(|link| link.machine_id == machine_id && link.team_id == team_id)
        .collect::<Vec<_>>();
    match matches.pop() {
        Some(link) if matches.is_empty() && link.owner => Ok(link),
        _ => Err(Refusal::new("forbidden", "Cloud machine is not an unambiguous authenticated owner link")),
    }
}

/// A machine state as the phone sees it: the app's status word, or `unknown`.
fn cloud_status(status: &str) -> &str {
    if !status.is_empty() && status.len() <= 32 && status.bytes().all(|b| b.is_ascii_lowercase() || b == b'_')
    {
        status
    } else {
        "unknown"
    }
}

/// The `cloud-directory` reply: whether the account pays for Cloud, and its
/// owned machines that are listed once. Carrier paths and owner markers are
/// never exposed to the phone.
pub(crate) fn cloud_directory_reply(snapshot: control::CloudLinks) -> Value {
    let mut counts = HashMap::<(String, String), usize>::new();
    for link in &snapshot.links {
        *counts.entry((link.machine_id.clone(), link.team_id.clone())).or_default() += 1;
    }
    let machines = snapshot
        .links
        .into_iter()
        .filter(|link| link.owner && counts.get(&(link.machine_id.clone(), link.team_id.clone())) == Some(&1))
        .map(|link| {
            serde_json::json!({
                "machine_id": link.machine_id,
                "team_id": link.team_id,
                "name": link.name,
                "status": cloud_status(&link.status),
                "ran": link.ran,
                // Whether a Cloud chat can open now (the app has the machine's live link). An
                // asleep machine is listed for the Chief's Computer card, never as a chat.
                "linked": link.socket.is_some(),
            })
        })
        .collect::<Vec<_>>();
    serde_json::json!({"paid": snapshot.paid, "desktops": snapshot.desktops, "machines": machines})
}

/// Return only authenticated Cloud machines ([`cloud_directory_reply`]).
async fn cloud_directory(sender: &ChannelSender, args: &Value) -> Result<(), Refusal> {
    if !args.is_object() || args.as_object().is_some_and(|object| !object.is_empty()) {
        return Err(Refusal::new("bad_request", "cloud-directory takes no arguments"));
    }
    let snapshot =
        control::request_cloud_links().await.map_err(|message| Refusal::new("unavailable", message))?;
    sender
        .send(Bytes::from(cloud_directory_reply(snapshot).to_string()))
        .await
        .map_err(|_| Refusal::new("closed", "phone channel closed"))
}

/// Open an authenticated Cloud carrier. The phone supplies ids only; the app
/// resolves the current owner link and socket, then the carrier's scoped ACP
/// adapter applies Web/phone mode and approval policy.
async fn cloud_acpmux(
    sender: &ChannelSender,
    mut receiver: ChannelReceiver,
    args: &Value,
) -> Result<(), Refusal> {
    let object = args
        .as_object()
        .ok_or_else(|| Refusal::new("bad_request", "cloud-acpmux arguments must be an object"))?;
    if object.keys().any(|key| key != "machine_id" && key != "team_id") {
        return Err(Refusal::new("bad_request", "cloud-acpmux accepts only machine_id and team_id"));
    }
    let machine_id = cloud_id(object.get("machine_id"), "machine_id")?;
    let team_id = cloud_id(object.get("team_id"), "team_id")?;
    let snapshot =
        control::request_cloud_links().await.map_err(|message| Refusal::new("unavailable", message))?;
    let link = owned_cloud_link(snapshot.links, &machine_id, &team_id)?;
    let path =
        link.socket.ok_or_else(|| Refusal::new("unavailable", "Cloud machine link has no carrier socket"))?;
    if !path.is_absolute() {
        return Err(Refusal::new("unavailable", "Cloud machine link has an invalid carrier socket"));
    }
    let socket = UnixStream::connect(&path)
        .await
        .map_err(|error| Refusal::new("unavailable", format!("Cloud carrier unavailable: {error}")))?;
    let (read, mut write) = socket.into_split();
    let mut read = BufReader::new(read);
    timeout(Duration::from_secs(5), cloud_mobile_handshake(&mut read, &mut write))
        .await
        .map_err(|_| Refusal::new("timeout", "Cloud carrier handshake timed out"))??;
    let mut native_line = Vec::new();
    let mut phone_message = MessageAssembler::default();
    let mut adapter = CloudAcpAdapter::new(machine_id.clone(), team_id.clone());
    let mut tick = tokio::time::interval(Duration::from_secs(1));
    let served = async {
        loop {
            tokio::select! {
                event = receiver.recv() => match event {
                    Some(ChannelEvent::Data(bytes)) => {
                        let Some(message) = phone_message.push(&bytes)? else { continue; };
                        let request: Value = serde_json::from_str(message.as_str())
                            .map_err(|_| Refusal::new("bad_request", "Cloud ACP frame is not JSON"))?;
                        let effects = adapter.phone(request).map_err(|_| Refusal::new("bad_request", "Cloud ACP request refused"))?;
                        if apply_cloud_effects(&mut write, sender, effects).await.is_err() { break; }
                    }
                    Some(ChannelEvent::Closed(_)) | None => break,
                },
                native = read_cloud_line(&mut read, &mut native_line) => {
                    let line = native?;
                    let response: Value = serde_json::from_slice(&line)
                        .map_err(|_| Refusal::new("unavailable", "Cloud carrier returned invalid JSON"))?;
                    let effects = adapter.native(response).map_err(|_| Refusal::new("unavailable", "Cloud native reply refused"))?;
                    if apply_cloud_effects(&mut write, sender, effects).await.is_err() { break; }
                }
                _ = tick.tick() => {
                    let effects = adapter.expire();
                    if apply_cloud_effects(&mut write, sender, effects).await.is_err() { break; }
                }
            }
        }
        Ok::<(), Refusal>(())
    }
    .await;
    // However the channel ended, a start still in flight closes its empty tab on the machine
    // (best effort: the carrier may be gone too).
    let _ = apply_cloud_effects(&mut write, sender, adapter.abandon()).await;
    served
}

const MAX_CLOUD_NATIVE_LINE: usize = 8 * 1024 * 1024;

// The app already dialed the authenticated native carrier. Identify the VM's
// supported policy before marking this connection mobile; an old daemon may
// accept unknown client capabilities without enforcing them.
async fn cloud_mobile_handshake<R, W>(read: &mut R, write: &mut W) -> Result<(), Refusal>
where
    R: tokio::io::AsyncBufRead + Unpin,
    W: tokio::io::AsyncWrite + Unpin,
{
    for request in [
        serde_json::json!({"cmd":"identify","id":"cloud-mobile-identify"}),
        serde_json::json!({"cmd":"set-client-info","id":"cloud-mobile-host",
            "kind":"ios","device_kind":"iphone",
            "capabilities":["cloud-mobile-chat-v1","conversation-tabs-v1","agent-session-tabs-v1"]}),
    ] {
        write
            .write_all(request.to_string().as_bytes())
            .await
            .map_err(|_| Refusal::new("unavailable", "Cloud carrier closed"))?;
        write.write_all(b"\n").await.map_err(|_| Refusal::new("unavailable", "Cloud carrier closed"))?;
        let bytes = read_cloud_line(read, &mut Vec::new()).await?;
        let response: Value = serde_json::from_slice(&bytes)
            .map_err(|_| Refusal::new("unavailable", "Cloud carrier returned an invalid handshake"))?;
        if response.get("id") != request.get("id")
            || response.get("ok").and_then(Value::as_bool) != Some(true)
        {
            return Err(Refusal::new("forbidden", "Cloud carrier refused mobile chat handshake"));
        }
        if request["cmd"] == "identify"
            && !response
                .pointer("/data/capabilities")
                .and_then(Value::as_array)
                .is_some_and(|caps| caps.iter().any(|cap| cap == "cloud-mobile-chat-v1"))
        {
            return Err(Refusal::new(
                "forbidden",
                "Cloud machine does not support phone prompt restrictions",
            ));
        }
    }
    Ok(())
}

async fn read_cloud_line<R: tokio::io::AsyncBufRead + Unpin>(
    reader: &mut R,
    line: &mut Vec<u8>,
) -> Result<Vec<u8>, Refusal> {
    loop {
        let chunk =
            reader.fill_buf().await.map_err(|_| Refusal::new("unavailable", "Cloud carrier closed"))?;
        if chunk.is_empty() {
            return Err(Refusal::new("unavailable", "Cloud carrier closed"));
        }
        let newline = chunk.iter().position(|byte| *byte == b'\n');
        let take = newline.unwrap_or(chunk.len());
        if line.len().saturating_add(take) > MAX_CLOUD_NATIVE_LINE {
            return Err(Refusal::new("bad_request", "Cloud carrier line is too large"));
        }
        line.extend_from_slice(&chunk[..take]);
        reader.consume(take + usize::from(newline.is_some()));
        if newline.is_some() {
            if line.last() == Some(&b'\r') {
                line.pop();
            }
            return Ok(std::mem::take(line));
        }
        // Keep the accumulated bytes outside the future. If select! cancels this
        // read while a phone frame arrives, the next poll resumes from this exact
        // partial line instead of dropping it.
    }
}

async fn apply_cloud_effects(
    write: &mut tokio::net::unix::OwnedWriteHalf,
    sender: &ChannelSender,
    effects: CloudAcpEffects,
) -> Result<(), ()> {
    for value in effects.to_native {
        let bytes = serde_json::to_vec(&value).map_err(|_| ())?;
        write.write_all(&bytes).await.map_err(|_| ())?;
        write.write_all(b"\n").await.map_err(|_| ())?;
    }
    for value in effects.to_phone {
        let bytes = serde_json::to_vec(&value).map_err(|_| ())?;
        sender.send(Bytes::from(bytes)).await.map_err(|_| ())?;
    }
    Ok(())
}

async fn echo(sender: &ChannelSender, mut receiver: ChannelReceiver) -> Result<(), Refusal> {
    while let Some(ChannelEvent::Data(bytes)) = receiver.recv().await {
        if sender.send(bytes).await.is_err() {
            break;
        }
    }
    Ok(())
}

fn valid_session_name(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 64
        && !name.starts_with('.')
        && name.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.'))
}

/// The filter a spliced daemon line passes through.
#[derive(Clone)]
enum LinePolicy {
    /// A phone's daemon lane.
    Daemon(DaemonPolicy),
    /// A machine peer's daemon lane.
    Machine(crate::machine_policy::MachinePolicy),
    /// The Chief lane, and the phone hostd marks it as before its first line if the owner dials the
    /// app's acpmux, or else judges by its record ([`Lane::Chief`]): `None` for a machine peer.
    Chief(ChiefPolicy, Option<(String, Lane)>),
}

impl LinePolicy {
    /// The verdict, and for `Forward` the exact bytes to send: the daemon
    /// lane sends the line as it came; the Chief lane sends the object it
    /// checked, serialized again, so a duplicate key cannot mean one thing to
    /// the filter and another to the owner.
    fn evaluate(&self, line: &[u8]) -> (Verdict, Option<Vec<u8>>) {
        match self {
            Self::Daemon(policy) => (policy.evaluate(line), None),
            Self::Machine(policy) => (policy.evaluate(line), None),
            Self::Chief(policy, _) => {
                let verdict = policy.evaluate(line);
                let canonical = matches!(verdict, Verdict::Forward)
                    .then(|| {
                        serde_json::from_slice::<Value>(line).ok().and_then(|v| serde_json::to_vec(&v).ok())
                    })
                    .flatten();
                (verdict, canonical)
            }
        }
    }

    /// The daemon line the phone gets (`line` ends with its newline), or
    /// nothing. The daemon lane forwards every line as it came.
    fn reply(&self, line: Vec<u8>) -> Option<Vec<u8>> {
        match self {
            Self::Daemon(_) | Self::Machine(_) => Some(line),
            Self::Chief(policy, _) => {
                let body = line.strip_suffix(b"\n").unwrap_or(&line);
                let mut out = policy.filter_reply(body)?;
                out.push(b'\n');
                Some(out)
            }
        }
    }
}

/// The `daemon` filter of a link: a `machine` peer's keeps the rules a phone had before T45.
fn daemon_line_policy(machine: bool, device_id: &str, host: Option<String>) -> LinePolicy {
    match machine {
        true => LinePolicy::Machine(
            crate::machine_policy::MachinePolicy::new(device_id).with_agent_tab_host(host),
        ),
        false => LinePolicy::Daemon(DaemonPolicy::new(device_id).with_agent_tab_host(host)),
    }
}

/// `daemon`: splice to the cmux-tui session socket, filtering every request line through
/// [`DaemonPolicy`] (a phone) or [`crate::machine_policy::MachinePolicy`] (a `machine` peer).
/// The Chief's conversation owner (`cmux-chief-*`) is never reachable this way: only through
/// `chief`.
async fn daemon(
    config: &ServiceConfig,
    peer: &Peer,
    machine: bool,
    args: &Value,
    sender: &ChannelSender,
    receiver: ChannelReceiver,
) -> Result<(), Refusal> {
    let named = args.get("session").and_then(Value::as_str);
    let session = named.unwrap_or(&config.default_session);
    // The Chief owner is reachable only through `chief` (the default macOS
    // volume is case-insensitive, hence the lowercase test and the path check).
    if !valid_session_name(session) || session.to_ascii_lowercase().starts_with("cmux-chief-") {
        return Err(Refusal::new("bad_request", "invalid session name"));
    }
    // Supervised by the app: only the app's own daemon, never another channel's or tag's.
    if config.default_socket.is_some() && named.is_some_and(|name| name != config.default_session) {
        return Err(Refusal::new("forbidden", "only this app's session is shared"));
    }
    let path = match (named, &config.default_socket) {
        (None, Some(socket)) => socket.clone(),
        _ => config.tui_socket_dir.join(format!("{session}.sock")),
    };
    let is_chief = |socket: &Path| path.to_string_lossy().eq_ignore_ascii_case(&socket.to_string_lossy());
    if config.chief_socket.as_ref().is_some_and(|chief| is_chief(&chief.path))
        || crate::chief_place::told().is_some_and(|told| is_chief(&told))
    {
        return Err(Refusal::new("bad_request", "invalid session name"));
    }
    // A cold Mac (T16): the app started hostd before its own daemon answered. The channel waits
    // here, telling the phone each step ("mac-starting"), instead of a refusal for a socket that
    // is not there yet or a list the restoring daemon holds past the phone's deadline.
    if config.default_socket.is_some() && session == config.default_session {
        let mut readiness = crate::daemon_ready::subscribe();
        crate::daemon_ready::wait_ready(&mut readiness, crate::daemon_ready::STALL, |now| async move {
            sender.send(Bytes::from(now.event_line())).await.is_ok()
        })
        .await?;
    }
    let policy = daemon_line_policy(machine, &peer.device_id, config.agent_tab_host.clone());
    // The workspace list's channel reads large lines (a page of rows, a whole tree) as compressed
    // envelopes when the phone asks (`link_deflate.rs`): the bytes that cost a slow link time.
    // A phone's channel on a stream of its own may be the one its Workspaces list is read on
    // (`list_first.rs`): the link's chat rows wait while it reads.
    let reads_list = crate::list_first::may_read_list(machine, sender.on_input_stream(), sender.lane());
    let list_gate = reads_list.then(|| crate::list_first::gate(&peer.session_id));
    // A terminal's channel asks for one deflate stream over all its lines instead
    // (cmux-mobile-link `stream_deflate.rs`): its lines are small and alike.
    let framing = DaemonFraming::asked(args);
    if matches!(framing, DaemonFraming::Stream(_)) {
        tracing::info!(session, "daemon channel sends its lines as one deflate stream");
    }
    splice(
        &path,
        session,
        policy,
        config.pairing.as_ref().map(|pairing| std::sync::Arc::clone(&pairing.spent_replies)),
        sender,
        receiver,
        peer.session_exposure.clone(),
        framing,
        list_gate,
    )
    .await
}

/// `chief`: splice to the Chief's conversation owner (the cmux-tui session
/// of the Mac's Chief home), every line both ways through [`ChiefPolicy`]: a phone's rules, or
/// for a `machine` peer the rules a phone had before T45 (`ChiefPolicy::for_machine`).
async fn chief(
    config: &ServiceConfig,
    peer: &Peer,
    machine: bool,
    args: &serde_json::Value,
    sender: &ChannelSender,
    receiver: ChannelReceiver,
) -> Result<(), Refusal> {
    let Some(owner) = config.chief_socket.as_ref() else {
        return Err(Refusal::new("unavailable", "Chief is not set up on this Mac"));
    };
    // Paired: this phone's question answers need its signature (chief_answers.rs).
    let policy = match &config.pairing {
        Some(pairing) => ChiefPolicy::signed(crate::chief_answers::AnswerCheck {
            mac: pairing.mac_device_id.clone(),
            phone: peer.device_id.clone(),
            trust: pairing.trust.clone(),
            spent: std::sync::Arc::clone(&pairing.spent_answers),
        }),
        None => ChiefPolicy::new(),
    };
    let policy = if machine { policy.for_machine() } else { policy };
    // A phone's Chief lane names the phone to the Chief's owner (T45) where it dials the app's acpmux.
    let lane = (!machine).then(|| (peer.device_id.clone(), Lane::Chief(owner.app_acpmux.clone())));
    // A page of messages or a chunk of a photo as base64 reads as a compressed envelope when the
    // phone asks (`link_deflate.rs`), as the workspace list's pages do. Never one stream: a
    // Chief channel's lines are large and unlike.
    let framing =
        if crate::link_deflate::asked(args) { DaemonFraming::Envelopes } else { DaemonFraming::Text };
    // Where the app says the owner listens, once it does (`chief_place.rs`).
    let path = crate::chief_place::socket(&owner.path).await;
    splice(&path, "chief", LinePolicy::Chief(policy, lane), None, sender, receiver, None, framing, None).await
}

/// Bound an unanswered ordered command; its splice closes on expiry. Terminal
/// sends, long-running `wait-for` reads and close handling never wait on this timer.
const SIDE_COMPLETION_WAIT: std::time::Duration = std::time::Duration::from_secs(30);

/// Splices one phone channel to a daemon socket. Responses and refusals
/// reach the phone as whole lines, never interleaved.
#[allow(clippy::too_many_arguments)] // one channel's whole splice: its socket, lane, policy, replies, ends, exposure and compression
async fn splice(
    path: &Path,
    label: &str,
    policy: LinePolicy,
    spent_replies: Option<std::sync::Arc<crate::mailbox::SpentReplies>>,
    sender: &ChannelSender,
    mut receiver: ChannelReceiver,
    exposure: Option<tokio::sync::watch::Receiver<crate::control::SessionExposure>>,
    mut framing: DaemonFraming,
    list_gate: Option<Arc<crate::list_first::Gate>>,
) -> Result<(), Refusal> {
    // The daemon lane: a new terminal opens in its pane's folder (with_pane_folder).
    let terminal_folders =
        matches!(policy, LinePolicy::Daemon(_) | LinePolicy::Machine(_)).then(|| path.to_path_buf());
    // A machine peer's group, pin and place requests are checked against the Mac's own state.
    let machine = matches!(policy, LinePolicy::Machine(_));
    let reply_phone = match &policy {
        LinePolicy::Daemon(daemon) => Some((daemon.device_id().to_owned(), Lane::Phone)),
        LinePolicy::Machine(machine) => Some((machine.device_id().to_owned(), Lane::Machine)),
        LinePolicy::Chief(_, lane) => lane.clone(),
    };
    let socket = UnixStream::connect(path)
        .await
        .map_err(|e| Refusal::new("unavailable", format!("cmux-tui session {label}: {e}")))?;
    let (daemon_read, mut daemon_write) = socket.into_split();
    let mut daemon_reader = BufReader::with_capacity(64 * 1024, daemon_read);
    // A phone's or a machine's lane is a remote device's before its first line reaches the daemon.
    // A phone's Chief lane is marked that phone's lane only, not a remote device's: it reaches the
    // Chief's conversation owner (`cmux-chief-*`, chief_policy.rs), a session of conversations
    // the person opens as on the Mac, never the Mac's workspaces where an incognito one lives.
    // An older daemon, or a Chief lane left unmarked, leaves hostd to judge the lane's agent verbs.
    let mut marked = LaneGuard::default();
    if let Some((device, lane)) = &reply_phone {
        marked = mark_remote(&mut daemon_reader, &mut daemon_write, device, lane, label).await?;
    }
    let (lines_tx, mut lines_rx) = mpsc::channel::<Vec<u8>>(256);
    // The daemon lane: the phone's terminal size claims, released when it
    // leaves on purpose (size_release.rs).
    let claims = terminal_folders.is_some();
    let _active = claims.then(crate::size_release::ActiveSplice::begin);
    let pending = Arc::new(crate::size_release::PendingReleases::default());

    let side_completion = Arc::new(crate::side_completion::SideCompletion::default());
    // Clear pending mutation authority before the service closes, even if its
    // child tasks have only been scheduled for cancellation.
    let _completion_scope = side_completion.scope();
    let completed = Arc::clone(&side_completion);

    // Daemon → phone, whole lines.
    let daemon_lines = lines_tx.clone();
    let reply_policy = policy.clone();
    let daemon_exposure = exposure.clone();
    let request_exposure = daemon_exposure.clone();
    let answers = Arc::clone(&pending);
    let (held_tx, mut held_rx) = crate::lane_buffer::buffer(crate::lane_buffer::LANE_BUFFER_BYTES);
    let daemon_socket = tokio::spawn(async move {
        let mut reader = daemon_reader;
        loop {
            let mut line = Vec::new();
            match reader.read_until(b'\n', &mut line).await {
                Ok(0) | Err(_) => return,
                Ok(_) => {
                    // hostd's own releases: answered to hostd, not the phone.
                    if answers.answer(&line) {
                        continue;
                    }
                    let line = completed.answer(line);
                    let Some(line) = reply_policy.reply(line) else { continue };
                    let Some(line) = exposed_daemon_line(line, daemon_exposure.as_ref()) else { continue };
                    // Held for the link, not sent at its speed: the daemon's socket is read
                    // while a slow link drains (lane_buffer.rs).
                    if held_tx.send(line).await.is_err() {
                        return;
                    }
                }
            }
        }
    });
    // The held lines, to the link in order. Ends when the daemon's reader has ended and every
    // line it read is handed on, so the daemon closing still means "nothing more to send".
    let mut from_daemon = tokio::spawn(async move {
        while let Some(held) = held_rx.recv().await {
            if daemon_lines.send(held.line).await.is_err() {
                return;
            }
        }
    });

    // Cold/invalidated side queries wait only in this bounded worker. `send`
    // continues on the input task while the cache refreshes on its own socket.
    let cache = terminal_folders.clone().map(crate::workspace_cache::WorkspaceCache::start);
    let (side_tx, mut side_rx) = mpsc::channel::<(Vec<u8>, Verdict)>(256);
    let (ready_tx, mut side_ready) = mpsc::channel::<Verdict>(256);
    let side_cache = cache.clone();
    // JoinSet also aborts this worker if the service future is cancelled.
    let mut side_workers = tokio::task::JoinSet::new();
    side_workers.spawn(async move {
        while let Some((line, verdict)) = side_rx.recv().await {
            let Some(cache) = &side_cache else { return };
            // A machine peer's group, pin and place requests wait for the views their ownership
            // check reads (`machine_policy`); a new tab in a pane waits for the tree its folder
            // comes from (`with_pane_folder`). A phone's lines take no ownership check (T45).
            let needs = if machine {
                side_requirements(&line)
            } else {
                opens_in_pane(&line).then_some((true, false, false))
            };
            if let Some((tree, personal, layout)) = needs {
                cache.wait_for(tree, personal, layout).await;
            }
            let verdict = if machine { owned_check(cache, &line, verdict) } else { verdict };
            match verdict {
                Verdict::Refuse(answer) => {
                    crate::creation_log::log_refused(&line, answer.as_bytes());
                    if ready_tx.send(Verdict::Refuse(answer)).await.is_err() {
                        return;
                    }
                }
                _ => {
                    // A terminal-output wait is a read, not a mutation barrier.
                    // Forward it in order after earlier mutations, then let the
                    // daemon own its requested timeout while later commands run.
                    // Its response keeps the original ID and needs no cache invalidation.
                    // A terminal view request (attach, size claim, lease refresh,
                    // liveness ping) goes the same way: its answer rides behind the
                    // terminal's own output, and on a slow link waiting for it held
                    // every later lease refresh here until the daemon's 8 s lease ran
                    // out and the Mac pane flipped back to its own grid (T12).
                    if is_terminal_wait(&line) || is_terminal_view_request(&line) {
                        if ready_tx.send(Verdict::Rewrite(line)).await.is_err() {
                            return;
                        }
                        continue;
                    }
                    let changes_state = changes_cached_state(&line);
                    let line = with_pane_folder(cache.tree().as_deref(), line);
                    let Some((line, completion)) =
                        side_completion.prepare(line, changes_state.then(|| cache.clone()))
                    else {
                        return;
                    };
                    if ready_tx.send(Verdict::Rewrite(line)).await.is_err() {
                        return;
                    }
                    // Only this worker waits. Terminal sends, daemon replies,
                    // close handling and size release remain live on their tasks.
                    if !matches!(tokio::time::timeout(SIDE_COMPLETION_WAIT, completion).await, Ok(Ok(()))) {
                        side_completion.expired();
                        return;
                    }
                }
            }
        }
    });

    // This channel's reads of the Workspaces list (`list_first.rs`), gone with the channel.
    let list_read = list_gate.map(|gate| Arc::new(crate::list_first::Read::new(gate)));
    let list_asked = list_read.clone();
    // Phone → daemon, filtered.
    let refusals = lines_tx;
    let releases = Arc::clone(&pending);
    let mut stopping = crate::size_release::stopping();
    let mut to_daemon = tokio::spawn(async move {
        let mut pending: Vec<u8> = Vec::new();
        let mut sized = crate::size_release::SizeClaims::default();
        loop {
            let event = tokio::select! {
                ready = side_ready.recv(), if claims => {
                    let Some(ready) = ready else { return };
                    match ready {
                        Verdict::Rewrite(mut line) => {
                            if let Some(answer) = daemon_exposure_refusal(&line, request_exposure.as_ref()) {
                                crate::creation_log::log_refused(&line, &answer);
                                if refusals.send(answer).await.is_err() { return; }
                                continue;
                            }
                            sized.observe(&line);
                            line.push(b'\n');
                            if daemon_write.write_all(&line).await.is_err() { return; }
                        }
                        Verdict::Refuse(answer) => {
                            let mut answer = answer.into_bytes();
                            answer.push(b'\n');
                            if refusals.send(answer).await.is_err() { return; }
                        }
                        Verdict::Forward => unreachable!("side worker returns the checked line"),
                    }
                    continue;
                }
                event = receiver.recv() => event,
                // hostd is stopping (iPhone connections off, the app quitting).
                () = async { drop(stopping.wait_for(|stopping| *stopping).await) }, if claims => {
                    release_claims(&sized, &releases, &mut daemon_write, crate::size_release::ReleaseReason::Stopping).await;
                    return;
                }
            };
            let bytes = match event {
                Some(ChannelEvent::Data(bytes)) => bytes,
                Some(ChannelEvent::Closed(info)) => {
                    if claims && let Some(reason) = crate::size_release::ReleaseReason::for_close(&info) {
                        release_claims(&sized, &releases, &mut daemon_write, reason).await;
                    }
                    return;
                }
                None => return,
            };
            // Only the new bytes are scanned: the bytes held from earlier chunks have no
            // newline, so a long line in many chunks costs one pass, not one per chunk.
            let mut from = pending.len();
            pending.extend_from_slice(&bytes);
            while let Some(at) = pending[from..].iter().position(|&b| b == b'\n') {
                let newline = from + at;
                from = 0;
                let mut line: Vec<u8> = pending.drain(..=newline).collect();
                line.pop();
                if line.last() == Some(&b'\r') {
                    line.pop();
                }
                if line.iter().all(u8::is_ascii_whitespace) {
                    continue;
                }
                // The list is being read on this channel, until the phone has its last page.
                if let Some(read) = &list_asked {
                    read.heard(&line);
                }
                let refused = marked.refusal(&line).await;
                if let Some(answer) =
                    refused.or_else(|| daemon_exposure_refusal(&line, request_exposure.as_ref()))
                {
                    crate::creation_log::log_refused(&line, &answer);
                    if refusals.send(answer).await.is_err() {
                        return;
                    }
                    continue;
                }
                let (verdict, canonical) = policy.evaluate(&line);
                // Every request hostd refuses itself is logged with its reason.
                if let Verdict::Refuse(answer) = &verdict {
                    crate::creation_log::log_refused(&line, answer.as_bytes());
                }
                if let Some(canonical) = canonical {
                    line = canonical;
                }
                // A reply to a terminal notification is answered locally. Keep it
                // in the input task so it cannot be confused with an ordinary rewrite.
                if matches!(verdict, Verdict::Forward)
                    && let (Some(path), Some((phone, _))) = (&terminal_folders, &reply_phone)
                    && is_notification_reply(&line)
                {
                    let mut answer = crate::mailbox_apply::answer_notification_reply(
                        path,
                        phone,
                        spent_replies.as_deref(),
                        &line,
                        request_exposure.as_ref(),
                    )
                    .await
                    .into_bytes();
                    answer.push(b'\n');
                    if refusals.send(answer).await.is_err() {
                        return;
                    }
                    continue;
                }
                // Preserve ordering for commands/mutations. Only explicit terminal
                // input bypasses a side query waiting for its cached snapshots.
                let checked = match &verdict {
                    Verdict::Forward => Some(&line),
                    Verdict::Rewrite(checked) => Some(checked),
                    Verdict::Refuse(_) => None,
                };
                if claims
                    && checked.is_some_and(|line| !is_terminal_input(line) && !is_notification_reply(line))
                {
                    let request = checked.unwrap().clone();
                    if side_tx.try_send((request, verdict)).is_err() {
                        let mut answer = side_busy(&line).into_bytes();
                        crate::creation_log::log_refused(&line, &answer);
                        answer.push(b'\n');
                        if refusals.send(answer).await.is_err() {
                            return;
                        }
                    }
                    continue;
                }
                match verdict {
                    Verdict::Forward => {
                        if claims {
                            sized.observe(&line);
                        }
                        line.push(b'\n');
                        if daemon_write.write_all(&line).await.is_err() {
                            return;
                        }
                    }
                    Verdict::Rewrite(mut line) => {
                        if claims {
                            sized.observe(&line);
                        }
                        line.push(b'\n');
                        if daemon_write.write_all(&line).await.is_err() {
                            return;
                        }
                    }
                    Verdict::Refuse(answer) => {
                        let mut answer = answer.into_bytes();
                        answer.push(b'\n');
                        if refusals.send(answer).await.is_err() {
                            return;
                        }
                    }
                }
            }
            if pending.len() > MAXIMUM_LINE_BYTES {
                let mut answer =
                    crate::policy::error_line(None, "too_large", "request exceeds 4 MiB").into_bytes();
                answer.push(b'\n');
                let _ = refusals.send(answer).await;
                return;
            }
        }
    });

    // Why the lane ended, for the log: a phone's list that lost its channel on a link that was
    // up left no trace on either side of who closed it (2026-12-09).
    let ended;
    loop {
        tokio::select! {
            line = lines_rx.recv() => match line {
                Some(line) => {
                    let Some(line) = exposed_daemon_line(line, exposure.as_ref()) else { continue };
                    // The list's last page, once the phone has it, ends what waits for the list.
                    let last_page = list_read.as_ref().filter(|read| read.last_page(&line)).cloned();
                    let Some(frame) = framing.frame(line).await else {
                        ended = "the line compressor failed";
                        break;
                    };
                    let sent = sender.send(frame).await;
                    if let Some(read) = last_page {
                        read.last_page_sent(crate::list_first::LAST_PAGE_WAIT);
                    }
                    if sent.is_err() {
                        ended = "the phone's channel is gone";
                        // The phone is gone (its close frame, a removed phone). Its
                        // close reaches the phone-to-daemon task, which releases its
                        // sizes: let that finish (bounded) instead of aborting it,
                        // or the daemon reads end of file first and holds the grid.
                        if claims {
                            let _ = tokio::time::timeout(
                                crate::size_release::RELEASE_WAIT + std::time::Duration::from_millis(300),
                                async {
                                    loop {
                                        tokio::select! {
                                            _ = &mut to_daemon => return,
                                            line = lines_rx.recv() => if line.is_none() { return },
                                        }
                                    }
                                },
                            )
                            .await;
                        }
                        break;
                    }
                }
                None => {
                    ended = "no more lines";
                    break;
                }
            },
            _ = &mut to_daemon => {
                ended = "the phone closed the channel";
                // The phone closed or broke policy; drain what the daemon
                // already answered, briefly, then end.
                while let Ok(Some(line)) = tokio::time::timeout(std::time::Duration::from_millis(200), lines_rx.recv()).await {
                    if let Some(line) = exposed_daemon_line(line, exposure.as_ref())
                        && let Some(frame) = framing.frame(line).await
                    {
                        let _ = sender.send(frame).await;
                    }
                }
                break;
            }
            _ = &mut from_daemon => {
                // The daemon ends a connection it could not write to for 2 s (a link that took
                // nothing while its lines queued here), or when it stops.
                ended = "the daemon closed its connection";
                while let Ok(line) = lines_rx.try_recv() {
                    if let Some(line) = exposed_daemon_line(line, exposure.as_ref())
                        && let Some(frame) = framing.frame(line).await
                    {
                        let _ = sender.send(frame).await;
                    }
                }
                break;
            }
        }
    }
    tracing::info!(session = label, why = ended, queued = lines_rx.len(), "daemon lane ended");
    side_workers.abort_all();
    to_daemon.abort();
    from_daemon.abort();
    daemon_socket.abort();
    Ok(())
}

/// Check again after the side worker's awaits and when draining queued replies.
/// A policy sampled at ingress cannot authorize a later write or publication.
fn daemon_exposure_refusal(
    line: &[u8],
    exposure: Option<&tokio::sync::watch::Receiver<crate::control::SessionExposure>>,
) -> Option<Vec<u8>> {
    let exposure = exposure?;
    if !crate::acpmux_policy::daemon_request_blocked(&String::from_utf8_lossy(line), &exposure.borrow()) {
        return None;
    }
    let request = serde_json::from_slice::<Value>(line).ok();
    let mut answer = crate::policy::error_line(
        request.as_ref().and_then(|request| request.get("id")),
        "forbidden",
        "chat is not exposed",
    )
    .into_bytes();
    answer.push(b'\n');
    Some(answer)
}

/// How a `daemon` channel's lines cross the link.
enum DaemonFraming {
    /// As text.
    Text,
    /// A compressed envelope per long line (`link_deflate.rs`), for a phone that asked with
    /// `compression: "deflate"`.
    Envelopes,
    /// One deflate stream over every line (cmux-mobile-link `stream_deflate.rs`), for a phone
    /// that asked with `compression: "deflate-stream"`. `None` once the compressor failed: the
    /// stream cannot go on, and the channel ends.
    Stream(Option<cmux_mobile_link::stream_deflate::StreamEncoder>),
}

impl DaemonFraming {
    fn asked(args: &Value) -> Self {
        if cmux_mobile_link::stream_deflate::asked(args) {
            Self::Stream(Some(cmux_mobile_link::stream_deflate::StreamEncoder::new()))
        } else if crate::link_deflate::asked(args) {
            Self::Envelopes
        } else {
            Self::Text
        }
    }

    /// A daemon line as the link frame. An envelope carries the line's text without its
    /// newline (the phone reads where it ends from its header) and only when it is long
    /// enough to gain (`link_deflate::frame`); the stream carries every line whole, newline
    /// included. `None` when the stream's compressor failed: no later line could be read, so
    /// the channel ends.
    async fn frame(&mut self, line: Vec<u8>) -> Option<Bytes> {
        match self {
            Self::Text => Some(Bytes::from(line)),
            Self::Envelopes => Some(envelope_frame(line).await),
            Self::Stream(encoder) => {
                let framed = encoder.as_mut().and_then(|encoder| encoder.frames(&line));
                if framed.is_none() {
                    *encoder = None;
                }
                framed
            }
        }
    }
}

async fn envelope_frame(line: Vec<u8>) -> Bytes {
    if line.len() < crate::link_deflate::DAEMON_MIN_BYTES {
        return Bytes::from(line);
    }
    let text_end = if line.last() == Some(&b'\n') { line.len() - 1 } else { line.len() };
    match std::str::from_utf8(&line[..text_end]) {
        Ok(text) => {
            let framed = crate::link_deflate::frame(true, text).await;
            // Not smaller: the line goes as text, with its newline.
            if framed.first() == Some(&crate::link_deflate::MARKER) { framed } else { Bytes::from(line) }
        }
        Err(_) => Bytes::from(line),
    }
}

fn exposed_daemon_line(
    line: Vec<u8>,
    exposure: Option<&tokio::sync::watch::Receiver<crate::control::SessionExposure>>,
) -> Option<Vec<u8>> {
    let Some(exposure) = exposure else { return Some(line) };
    let state = exposure.borrow().clone();
    if !state.available {
        return None;
    }
    // Terminal streams also carry non-JSON lines, which have no chat projection.
    if serde_json::from_slice::<Value>(&line).is_err() {
        return Some(line);
    }
    crate::acpmux_policy::filter_daemon_response(&String::from_utf8_lossy(&line), &state)
        .map(|filtered| format!("{filtered}\n").into_bytes())
}

fn is_terminal_wait(line: &[u8]) -> bool {
    serde_json::from_slice::<Value>(line)
        .ok()
        .is_some_and(|request| request.get("cmd").and_then(Value::as_str) == Some("wait-for"))
}

/// The requests a phone's terminal view sends on its attach channel: the attach,
/// its size claim and lease refresh (`resize-surface`), the release, the activity
/// note and the liveness `ping`. None changes a workspace, group or layout the
/// ownership cache holds, and none is a barrier for a later request: the side
/// worker forwards each in order and goes on without waiting for its answer.
/// The answer still reaches the phone, after the output already on its way.
fn is_terminal_view_request(line: &[u8]) -> bool {
    serde_json::from_slice::<Value>(line).ok().is_some_and(|request| {
        matches!(
            request.get("cmd").and_then(Value::as_str),
            Some(
                "attach-surface" | "resize-surface" | "release-surface-size" | "note-size-activity" | "ping"
            )
        )
    })
}

/// Reads do not dirty the cached state. Unknown operations conservatively do.
fn changes_cached_state(line: &[u8]) -> bool {
    let Ok(request) = serde_json::from_slice::<Value>(line) else { return true };
    !request.get("cmd").and_then(Value::as_str).is_some_and(|cmd| {
        cmd.starts_with("list-") || matches!(cmd, "identify" | "set-client-info" | "subscribe")
    })
}

fn side_busy(line: &[u8]) -> String {
    let request = serde_json::from_slice::<Value>(line).unwrap_or(Value::Null);
    let id = request.get("id");
    if request.get("protocol").and_then(Value::as_str) == Some("cmux.protocol/2") {
        serde_json::json!({"id":id, "protocol":"cmux.protocol/2", "type":"response", "ok":false,
            "error":{"code":"busy", "message":"too many pending side requests", "retryable":true}})
        .to_string()
    } else {
        crate::policy::error_line(id, "busy", "too many pending side requests")
    }
}

/// Text, named keys, and clear-history (which can write a fallback key) share
/// the input path, preserving wire order while bypassing workspace queries.
fn is_terminal_input(line: &[u8]) -> bool {
    serde_json::from_slice::<Value>(line).ok().is_some_and(|v| {
        matches!(v.get("cmd").and_then(Value::as_str), Some("send" | "send-key" | "clear-history"))
            && (v.get("surface").and_then(Value::as_u64).is_some()
                || v.get("terminal_id").and_then(Value::as_str).is_some())
    })
}

/// Whether `line` is a `notification-reply` request.
fn is_notification_reply(line: &[u8]) -> bool {
    serde_json::from_slice::<Value>(line)
        .ok()
        .is_some_and(|v| v.get("cmd").and_then(Value::as_str) == Some("notification-reply"))
}

/// Releases every terminal size the phone claimed on this channel and waits
/// (at most `RELEASE_WAIT`) for the daemon's answers, keeping the socket open
/// meanwhile: an end of file the daemon read before a release would be a
/// dropped view, which holds the grid.
async fn release_claims(
    claims: &crate::size_release::SizeClaims,
    pending: &crate::size_release::PendingReleases,
    daemon: &mut tokio::net::unix::OwnedWriteHalf,
    reason: crate::size_release::ReleaseReason,
) {
    if claims.is_empty() {
        return;
    }
    let lines = claims.release_lines();
    tracing::info!(?reason, terminals = lines.len(), "releasing the phone's terminal sizes");
    let mut batch = Vec::new();
    for (id, line) in lines {
        pending.add(id);
        batch.extend_from_slice(&line);
        batch.push(b'\n');
    }
    if daemon.write_all(&batch).await.is_err() {
        return;
    }
    pending.wait(crate::size_release::RELEASE_WAIT).await;
}

/// The acpmux WebSocket address and token.
fn acpmux_endpoint(target: &AcpmuxTarget) -> Result<(String, Option<String>), Refusal> {
    match target {
        AcpmuxTarget::Fixed { url, token } => Ok((url.clone(), token.clone())),
        AcpmuxTarget::Supplied(endpoint) => endpoint
            .borrow()
            .clone()
            .ok_or_else(|| Refusal::new("unavailable", "acpmux is not running in the app")),
        AcpmuxTarget::Home(home) => {
            let path = home.join("config.json");
            let text = std::fs::read_to_string(&path)
                .map_err(|e| Refusal::new("unavailable", format!("acpmux config {}: {e}", path.display())))?;
            let config: Value = serde_json::from_str(&text)
                .map_err(|_| Refusal::new("unavailable", "acpmux config is not JSON"))?;
            let websocket = config
                .get("websocket")
                .ok_or_else(|| Refusal::new("unavailable", "acpmux has no web listener"))?;
            let listen = websocket
                .get("listen")
                .and_then(Value::as_str)
                .ok_or_else(|| Refusal::new("unavailable", "acpmux web listener has no address"))?;
            let token = websocket.get("token").and_then(Value::as_str).map(str::to_owned);
            Ok((format!("ws://{listen}/"), token))
        }
    }
}

/// How long the `acpmux` service waits for the app to report a new endpoint.
const ACPMUX_WAIT: std::time::Duration = std::time::Duration::from_secs(15);
/// How long a phone's new `acpmux` channel waits for the app to hand over that phone's own
/// credential before it opens on the dashboard token (`acpmux`).
pub(crate) const PHONE_CREDENTIAL_WAIT: std::time::Duration = std::time::Duration::from_secs(5);

pub(crate) type AcpmuxSocket =
    tokio_tungstenite::WebSocketStream<tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>>;

/// Opens the acpmux loopback WebSocket with its bearer token.
pub(crate) async fn connect_acpmux(target: &AcpmuxTarget) -> Result<AcpmuxSocket, Refusal> {
    connect_acpmux_as(target, None).await
}

/// `connect_acpmux` with `credential` (a phone's own acpmux credential) in place of the
/// dashboard token.
pub(crate) async fn connect_acpmux_as(
    target: &AcpmuxTarget,
    credential: Option<&str>,
) -> Result<AcpmuxSocket, Refusal> {
    let (url, token) = acpmux_endpoint(target)?;
    let token = credential.map(str::to_owned).or(token);
    let mut request = url.into_client_request().map_err(|e| Refusal::new("unavailable", e.to_string()))?;
    if !request.uri().host().is_some_and(is_loopback_host) {
        return Err(Refusal::new("forbidden", "acpmux listener is not on loopback"));
    }
    if let Some(token) = token {
        request.headers_mut().insert(
            "authorization",
            format!("Bearer {token}").parse().map_err(|_| Refusal::new("unavailable", "bad acpmux token"))?,
        );
    }
    // acpmux's own limits (its `WS_MAX_MESSAGE_BYTES`): tungstenite's default 16 MiB frame made
    // the push watcher drop an older acpmux's 24.8 MB watch list and ask again, about once a
    // minute for hours (2026-11-06).
    let limits = tokio_tungstenite::tungstenite::protocol::WebSocketConfig::default()
        .max_message_size(Some(ACPMUX_MAX_MESSAGE_BYTES))
        .max_frame_size(Some(ACPMUX_MAX_MESSAGE_BYTES));
    let (socket, _) = cmux_egress::ws::connect_async_with_config(
        request,
        Some(limits),
        // Nagle off: requests are small frames, and one written before the
        // frame ahead of it was acknowledged (a key after a key, a cancel
        // after a prompt) would be held until that ACK came.
        true,
        "cmux_mobile_host::services::acpmux",
    )
    .await
    .map_err(|e| Refusal::new("unavailable", format!("acpmux: {e}")))?;
    Ok(socket)
}

/// `acpmux`: splice to the acpmux loopback WebSocket. One link data frame
/// carries one WebSocket text message in each direction.
///
/// The phone connects with its own acpmux credential (`control::phone_credential`), so acpmux
/// knows which phone it is and gives it what that phone's Full-access setting (Settings >
/// Devices on the Mac, on by default for a phone) allows. hostd forwards the phone's requests
/// as they are: no mode, option or prompt is refused here (T45, Aziz, 2026-12-06: "remove every
/// single thing that blocks the phone from doing something on the mac").
///
/// A channel that opens before the app has handed over the phone's credential waits for it, at
/// most [`PHONE_CREDENTIAL_WAIT`] (supervised only: nothing else hands one over). Without one
/// it runs on the dashboard token, and the moment the phone's credential arrives the channel
/// ends, so the phone opens it again as itself (`AcpmuxHub.onDown` reopens it at once). A
/// `machine` peer's request that acts on a chat still names it
/// ([`crate::acpmux_policy::machine_session_refusal`]).
async fn acpmux(
    config: &ServiceConfig,
    peer: &Peer,
    machine: bool,
    args: &Value,
    sender: &ChannelSender,
    mut receiver: ChannelReceiver,
) -> Result<(), Refusal> {
    if let Some(exposure) = &peer.session_exposure
        && !exposure.borrow().available
    {
        return Err(Refusal::new("forbidden", "session exposure state is unavailable"));
    }
    // Subscribed before the credential is read, so one handed over after it is heard.
    let mut credentials = control::phone_credentials_changed();
    let credential = if control::enabled() {
        control::wait_for_phone_credential(&peer.device_id, PHONE_CREDENTIAL_WAIT).await
    } else {
        control::phone_credential(&peer.device_id)
    };
    let own = match credential.as_deref() {
        Some(credential) => connect_acpmux_as(&config.acpmux, Some(credential)).await.ok(),
        None => None,
    };
    let as_phone = own.is_some();
    if !as_phone {
        tracing::warn!(
            phone = %peer.device_id,
            refused = credential.is_some(),
            "acpmux channel on the dashboard token: this phone's own credential is not here yet"
        );
    }
    let socket = match own {
        Some(socket) => socket,
        None => connect_dashboard(&config.acpmux).await?,
    };
    let (mut ws_sink, mut ws_source) = socket.split();
    // The phone reads the channel's zstd stream or deflate envelopes, as it asked
    // (`acpmux_framing.rs`).
    let mut framing = crate::acpmux_framing::AcpmuxFraming::asked(args);
    if framing.is_stream() {
        tracing::info!(phone = %peer.device_id, "acpmux channel sends its messages as one zstd stream");
    }
    let mut message = MessageAssembler::default();
    // What this channel's bytes are, for the minute's `chat traffic` line (`chat_traffic.rs`).
    let mut asked = crate::chat_traffic::Asked::default();
    // The other chats' rows go at a low rate (`acpmux_row_pace.rs`).
    let mut rows = crate::acpmux_row_pace::RowPace::for_channel(args);
    // A phone that reads its Workspaces list on this link gets the list first: the rows of chats
    // it has not open wait for it (`list_first.rs`). A machine peer reads no such list.
    let list_gate =
        (!machine && crate::list_first::asked(args)).then(|| crate::list_first::gate(&peer.session_id));
    if list_gate.is_some() {
        rows.hold_for_list();
    }
    let held_for_list = std::time::Instant::now();
    let list_settled = async {
        match list_gate {
            Some(gate) => gate.settled(crate::list_first::GRACE, crate::list_first::MOST).await,
            None => std::future::pending().await,
        }
    };
    tokio::pin!(list_settled);
    let mut listening = !as_phone;
    let mut exposure = peer.session_exposure.clone();
    let mut bound_sessions = HashSet::<String>::new();
    let mut pending_new = HashSet::<String>::new();
    let mut server_reply_ids = std::collections::HashMap::<String, String>::new();
    let mut restarting = false;
    loop {
        tokio::select! {
            // On the dashboard token: the phone's own credential (a new one, not the one acpmux
            // just refused) ends the channel, and the phone opens it again as itself.
            handed = credentials.changed(), if listening => {
                if handed.is_err() { listening = false; continue; }
                let now = control::phone_credential(&peer.device_id);
                if now.is_some() && now != credential {
                    tracing::info!(phone = %peer.device_id, "the phone's own acpmux credential arrived: reopening its channel");
                    break;
                }
            }
            changed = async {
                let Some(exposure) = exposure.as_mut() else { std::future::pending().await };
                exposure.changed().await
            }, if exposure.is_some() => {
                if changed.is_err() { break; }
                let state = exposure.as_ref().expect("exposure receiver").borrow().clone();
                if !state.available || bound_sessions.iter().any(|session| state.blocked.contains(session)) {
                    break;
                }
            }
            event = receiver.recv() => match event {
                Some(ChannelEvent::Data(bytes)) => {
                    let Some(text) = message.push(&bytes)? else { continue };
                    // Which chats the phone shows (`acpmux_row_pace.rs`): answered here, it
                    // changes only when a row goes, and acpmux never sees it.
                    if let Some(reply) = rows.note_hint(&text, std::time::Instant::now()) {
                        if let Some(reply) = reply {
                            let Some(framed) = framing.raw(Bytes::from(reply.into_bytes())).await else { break };
                            if sender.send(framed).await.is_err() {
                                break;
                            }
                        }
                        continue;
                    }
                    let hidden = exposure.as_ref().is_some_and(|receiver| crate::acpmux_policy::restricted(&receiver.borrow()));
                    let mut unknown = false;
                    let Some((text, dependencies)) = canonicalize_requests(&config.acpmux, &text, hidden, &mut unknown).await else {
                        tracing::warn!(unknown, "acpmux request refused: its session could not be resolved");
                        let answer = unresolved_reply(&text, unknown);
                        let Some(framed) = framing.raw(Bytes::from(answer)).await else { break };
                        let _ = sender.send(framed).await;
                        continue;
                    };
                    let state = exposure.as_ref().map(|receiver| receiver.borrow().clone()).unwrap_or_default();
                    if !state.available || dependencies.iter().any(|session| state.blocked.contains(session)) {
                        break;
                    }
                    let required = if machine { crate::acpmux_policy::machine_session_refusal(&text) } else { None };
                    if let Some(answer) = required.or_else(|| crate::acpmux_policy::exposure_refusal_with_replies(&text, &state, &bound_sessions, &server_reply_ids)) {
                        let Some(framed) = framing.raw(Bytes::from(answer.into_bytes())).await else { break };
                        if sender.send(framed).await.is_err() { break; }
                        continue;
                    }
                    if let Ok(value) = serde_json::from_str::<Value>(&text) {
                        let requests = match &value { Value::Array(items) => items.iter().collect::<Vec<_>>(), other => vec![other] };
                        for request in requests {
                            if request.get("method").and_then(Value::as_str).is_some_and(|method| method == "session/new" || method == "acp.session.new")
                                && let Some(id) = request.get("id") {
                                pending_new.insert(id.to_string());
                            }
                        }
                    }
                    bound_sessions.extend(dependencies);
                    // Bind every accepted session-targeting request, not only
                    // prompt/retry methods; info, events and mode changes also
                    // keep a live channel's exposure alive.
                    for (_, session) in crate::acpmux_policy::request_targets(&text) {
                        bound_sessions.insert(session.clone());
                    }
                    let latest = exposure.as_ref().map(|receiver| receiver.borrow().clone()).unwrap_or_default();
                    if !latest.available || bound_sessions.iter().any(|session| latest.blocked.contains(session))
                        || crate::acpmux_policy::exposure_refusal_with_replies(&text, &latest, &bound_sessions, &server_reply_ids).is_some() { break; }
                    if let Ok(value) = serde_json::from_str::<Value>(&text) {
                        let methodless = match &value { Value::Array(items) => items.iter().all(|item| item.get("method").is_none()), other => other.get("method").is_none() };
                        if methodless { for id in crate::acpmux_policy::response_ids(&text) { server_reply_ids.remove(&id); } }
                    }
                    // A phone draws no time breakdown: its rows come without one (`acpmux_lean.rs`).
                    let text = match (machine, crate::acpmux_lean::initialize(&text)) {
                        (false, Some(lean)) => lean,
                        _ => text,
                    };
                    // A phone's follow of its chat list goes on only while it may see what it
                    // saw when it read the list (`acpmux_list_follow.rs`).
                    let text = crate::acpmux_list_follow::request(&text, &peer.device_id, &latest).unwrap_or(text);
                    asked.note(&text);
                    rows.note_request(&text);
                    if ws_sink.send(Message::Text(text.into())).await.is_err() {
                        break;
                    }
                }
                _ => break,
            },
            // The list is whole, or nothing waits for it any more: the rows kept for it go.
            () = &mut list_settled, if rows.holds_for_list() => {
                let kept = rows.stats();
                tracing::info!(
                    phone = %peer.device_id,
                    held_ms = held_for_list.elapsed().as_millis() as u64,
                    rows = kept.list_held,
                    bytes = kept.list_held_bytes,
                    "acpmux rows waited for the Workspaces list"
                );
                rows.list_settled(std::time::Instant::now());
            }
            // A held row's interval ended.
            _ = async {
                match rows.due(std::time::Instant::now()) {
                    Some(at) => tokio::time::sleep_until(at.into()).await,
                    None => std::future::pending().await,
                }
            } => {
                let mut lost = false;
                // Judged again by what the phone may see now, not when the row was held.
                let state = exposure.as_ref().map(|receiver| receiver.borrow().clone()).unwrap_or_default();
                for text in rows.flush(std::time::Instant::now()) {
                    let Some(text) = crate::acpmux_policy::filter_response(&text, &state, &bound_sessions) else { continue };
                    let Some(framed) = framing.frame(Bytes::from(text.clone())).await else { lost = true; break };
                    crate::chat_traffic::count(&text, framed.len(), &mut asked);
                    if sender.send(framed).await.is_err() {
                        lost = true;
                        break;
                    }
                }
                if lost { break; }
            }
            message = ws_source.next() => match message {
                Some(Ok(Message::Text(text))) => {
                    let state = exposure.as_ref().map(|receiver| receiver.borrow().clone()).unwrap_or_default();
                    if !state.available || bound_sessions.iter().any(|session| state.blocked.contains(session)) { break; }
                    for (id, session) in crate::acpmux_policy::returned_sessions(&text) {
                        if pending_new.remove(&id) { bound_sessions.insert(session); }
                    }
                    let Some(text) = crate::acpmux_policy::filter_response(&text, &state, &bound_sessions) else { continue };
                    if let Ok(value) = serde_json::from_str::<Value>(&text) {
                        let requests = match &value { Value::Array(items) => items.iter().collect::<Vec<_>>(), other => vec![other] };
                        for request in requests {
                            if request.get("method").is_some() {
                                for (id, session) in crate::acpmux_policy::request_targets(&request.to_string()) {
                                    bound_sessions.insert(session.clone());
                                    server_reply_ids.insert(id, session);
                                }
                            }
                        }
                    }
                    let Some(text) = rows.take(text, std::time::Instant::now()) else { continue };
                    let Some(framed) = framing.frame(Bytes::from(text.clone())).await else { break };
                    crate::chat_traffic::count(&text, framed.len(), &mut asked);
                    if sender.send(framed).await.is_err() {
                        break;
                    }
                }
                Some(Ok(Message::Binary(bytes))) => {
                    let state = exposure.as_ref().map(|receiver| receiver.borrow().clone()).unwrap_or_default();
                    if state.configured || !state.available { break; }
                    let Some(bytes) = framing.raw(bytes).await else { break };
                    if sender.send(bytes).await.is_err() {
                        break;
                    }
                }
                Some(Ok(Message::Close(frame))) => {
                    restarting = restart_close(frame.as_ref());
                    break;
                }
                Some(Err(_)) | None => break,
                Some(Ok(_)) => {}
            },
        }
    }
    let _ = ws_sink.close().await;
    let paced = rows.stats();
    if paced.replaced > 0 || paced.told > 0 || paced.list_held > 0 {
        tracing::info!(
            phone = %peer.device_id,
            every_ms = rows.every().as_millis() as u64,
            rows_sent = paced.sent,
            rows_sent_bytes = paced.sent_bytes,
            rows_replaced = paced.replaced,
            rows_replaced_bytes = paced.replaced_bytes,
            open_told = paced.told,
            open_last = paced.open,
            list_held = paced.list_held,
            list_held_bytes = paced.list_held_bytes,
            "acpmux channel closed: the rows of chats not open on the phone went at a low rate"
        );
    }
    if restarting {
        // The daemon is being taken over (RFD 0082 path 5): the phone opens a fresh channel at
        // once and asks its reads in flight again there, instead of reading an `eof` as a lost
        // channel and backing off.
        return Err(Refusal::new(RESTARTING, "acpmux is restarting"));
    }
    Ok(())
}

/// The phone channel's close code when the acpmux daemon behind it closed its WebSocket with
/// 1012 (service restart: redial now). The phone's `AcpmuxConnection` reads it.
pub(crate) const RESTARTING: &str = "restarting";

/// Whether acpmux closed its WebSocket because it restarts (Close 1012, a take-over).
fn restart_close(frame: Option<&tokio_tungstenite::tungstenite::protocol::CloseFrame>) -> bool {
    frame.is_some_and(|frame| {
        frame.code == tokio_tungstenite::tungstenite::protocol::frame::coding::CloseCode::Restart
    })
}

/// The acpmux WebSocket on the dashboard token. Supervised, the app's acpmux may have
/// restarted on another port: ask the app once and retry with what it sends.
async fn connect_dashboard(target: &AcpmuxTarget) -> Result<AcpmuxSocket, Refusal> {
    match (connect_acpmux(target).await, target) {
        (Ok(socket), _) => Ok(socket),
        (Err(refusal), AcpmuxTarget::Supplied(endpoint)) if refusal.code == "unavailable" => {
            let mut endpoint = endpoint.clone();
            endpoint.borrow_and_update();
            control::emit(&control::Event::NeedAcpmux);
            let _ = tokio::time::timeout(ACPMUX_WAIT, endpoint.changed()).await;
            connect_acpmux(target).await
        }
        (Err(refusal), _) => Err(refusal),
    }
}

/// The error a phone gets for a message whose session could not be resolved (a slow or
/// failed `_acpmux/info`, a mismatched name): one error per request in it, each carrying that
/// request's own id, so the phone's waiter for it ends at once. An `id: null` error matched no
/// waiter: a photo's `_acpmux/file_put_begin` sat at "Uploading 0%" and a chat's history load
/// spun until the phone's own 30 s timeout, then again on every retry.
///
/// `unknown`: acpmux itself answered that it has no such session ([`Unresolved::Unknown`]). The
/// error then carries `data.reason` [`SESSION_UNKNOWN`], so the phone tells a chat that is gone
/// (it stops asking and closes the chat's empty tab) from an agent service that was slow (it
/// asks again). Without it a deleted chat's tab asked for its history for ever (cmux#82437).
fn unresolved_reply(text: &str, unknown: bool) -> String {
    let error = |id: Value| -> Value {
        let mut error = serde_json::json!({"code":-32602,"message":"Session exposure could not be resolved"});
        if unknown {
            error["data"] = serde_json::json!({"reason": SESSION_UNKNOWN});
        }
        serde_json::json!({"jsonrpc":"2.0","id":id,"error":error})
    };
    let ids = |value: &Value| value.get("method").is_some().then(|| value.get("id").cloned()).flatten();
    match serde_json::from_str::<Value>(text) {
        Ok(Value::Array(items)) => {
            let errors = items.iter().filter_map(ids).map(error).collect::<Vec<_>>();
            if errors.is_empty() { error(Value::Null).to_string() } else { Value::Array(errors).to_string() }
        }
        Ok(request) => error(ids(&request).unwrap_or(Value::Null)).to_string(),
        Err(_) => error(Value::Null).to_string(),
    }
}

/// `error.data.reason` of [`unresolved_reply`] when acpmux said it has no such session.
pub const SESSION_UNKNOWN: &str = "session.unknown";

/// Why a request's session was not resolved.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Unresolved {
    /// acpmux answered that no session matches the name: the chat is gone, or never was.
    Unknown,
    /// acpmux did not answer in time, could not be reached, or refused for another reason.
    NoAnswer,
}

/// Whether `error` is acpmux's not-found for a session (`session_name::not_found`: code -32002,
/// "no session matches ..."; `tests/fixtures/phone-chat-presence.json` holds acpmux to it).
fn is_unknown_session(error: &Value) -> bool {
    error.get("code").and_then(Value::as_i64) == Some(-32002)
        && error.get("message").and_then(Value::as_str).is_some_and(|m| m.starts_with("no session matches"))
}

/// Resolve aliases over a fresh trusted side socket. A fresh request id and
/// socket prevent a timed-out info reply from authorizing another target.
async fn trusted_session_query(target: &AcpmuxTarget, method: &str, params: Value) -> Option<Value> {
    trusted_session_reply(target, method, params).await?.ok()
}

/// [`trusted_session_query`]'s reply: the result, or acpmux's error. None when none came.
async fn trusted_session_reply(
    target: &AcpmuxTarget,
    method: &str,
    params: Value,
) -> Option<Result<Value, Value>> {
    let query = async {
        let mut socket = connect_acpmux(target).await.ok()?;
        let id = uuid::Uuid::new_v4().to_string();
        let request = serde_json::json!({"jsonrpc":"2.0","id":id,"method":method,"params":params});
        socket.send(Message::Text(request.to_string().into())).await.ok()?;
        while let Some(Ok(Message::Text(text))) = socket.next().await {
            let Ok(reply) = serde_json::from_str::<Value>(&text) else { continue };
            if reply.get("id").and_then(Value::as_str) != Some(&id) {
                continue;
            }
            if let Some(error) = reply.get("error") {
                return Some(Err(error.clone()));
            }
            return reply.get("result").cloned().map(Ok);
        }
        None
    };
    tokio::time::timeout(std::time::Duration::from_secs(5), query).await.ok().flatten()
}

async fn canonical_session(target: &AcpmuxTarget, session: &str) -> Result<String, Unresolved> {
    let info = serde_json::json!({"sessionId":session,"waitLogs":false});
    match trusted_session_reply(target, "_acpmux/info", info).await {
        Some(Ok(result)) => {
            result.get("sessionId").and_then(Value::as_str).map(str::to_owned).ok_or(Unresolved::NoAnswer)
        }
        Some(Err(error)) if is_unknown_session(&error) => Err(Unresolved::Unknown),
        Some(Err(_)) | None => Err(Unresolved::NoAnswer),
    }
}

/// The chat a brief runs in, from acpmux's own brief ledger (`_acpmux/briefs`), never the
/// phone's word: `Some(None)` when acpmux lists no such brief or it has no chat yet (acpmux then
/// answers the request itself), None when acpmux did not answer.
async fn brief_session(target: &AcpmuxTarget, brief: &str) -> Option<Option<String>> {
    let listed = trusted_session_query(target, "_acpmux/briefs", serde_json::json!({"limit":500})).await?;
    let rows = listed.get("briefs")?.as_array()?;
    Some(
        rows.iter()
            .find(|row| row.get("briefId").and_then(Value::as_str) == Some(brief))
            .and_then(|row| row.get("sessionId")?.as_str().map(str::to_owned)),
    )
}

/// Resolve every chat a phone's message reaches before exposure judges it. `hidden`: the person
/// hid at least one chat, so a request that reaches a chat through a brief (a steer) is resolved
/// to that chat too; with every chat exposed (the default) it goes as it is (T45).
/// None when one could not be resolved; `unknown` is then set when acpmux said the chat a
/// request names does not exist ([`Unresolved::Unknown`]).
async fn canonicalize_requests(
    target: &AcpmuxTarget,
    text: &str,
    hidden: bool,
    unknown: &mut bool,
) -> Option<(String, HashSet<String>)> {
    let mut value = serde_json::from_str::<Value>(text).ok()?;
    let mut dependencies = HashSet::new();
    let requests = match &mut value {
        Value::Array(items) => items.iter_mut().collect::<Vec<_>>(),
        other => vec![other],
    };
    for request in requests {
        if request.get("method").is_none() || crate::acpmux_policy::global_request(request) {
            continue;
        }
        let indirect = request.get("method").and_then(Value::as_str).is_some_and(|method| {
            matches!(
                method,
                "_acpmux/handoff_get"
                    | "_acpmux/handoff_draft"
                    | "_acpmux/handoff_start"
                    | "_acpmux/handoff_discard"
            )
        });
        let Some(params) = request.get_mut("params").and_then(Value::as_object_mut) else { continue };
        if hidden
            && let Some(brief) = params.get("briefId").and_then(Value::as_str)
            && !["sessionId", "session", "name"].iter().any(|key| params.contains_key(*key))
        {
            dependencies.extend(brief_session(target, brief).await?);
        }
        let named = ["sessionId", "session", "name"]
            .iter()
            .filter_map(|key| params.get(*key).and_then(Value::as_str))
            .map(str::to_owned)
            .collect::<Vec<_>>();
        if named.windows(2).any(|pair| pair[0] != pair[1]) {
            return None;
        }
        // A handoff id is an indirect capability: resolve both sides using the
        // trusted record, never a phone-supplied target. Its source capsule is
        // protected as well as the target that start/discard can mutate.
        let handoff_target = if indirect {
            if let Some(handoff_id) = params.get("handoffId").and_then(Value::as_str) {
                let handoff = trusted_session_query(
                    target,
                    "_acpmux/handoff_get",
                    serde_json::json!({"handoffId":handoff_id}),
                )
                .await?;
                let source = handoff.pointer("/source/sessionId")?.as_str()?.to_owned();
                let destination = handoff.pointer("/target/sessionId")?.as_str()?.to_owned();
                dependencies.insert(source);
                dependencies.insert(destination.clone());
                Some(destination)
            } else {
                None
            }
        } else {
            None
        };
        let canonical = match (named.first(), handoff_target) {
            (Some(named), Some(destination)) => {
                if canonical_session(target, named).await.ok()? != destination {
                    return None;
                }
                destination
            }
            (None, Some(destination)) => destination,
            (Some(named), None) => match canonical_session(target, named).await {
                Ok(canonical) => canonical,
                Err(why) => {
                    *unknown = why == Unresolved::Unknown;
                    return None;
                }
            },
            (None, None) => continue,
        };
        for key in ["sessionId", "session", "name"] {
            params.remove(key);
        }
        params.insert("sessionId".into(), Value::String(canonical));
    }
    Some((value.to_string(), dependencies))
}

/// The largest acpmux message a phone may send (a prompt with images).
pub const MAXIMUM_ACPMUX_MESSAGE_BYTES: usize = 32 * 1024 * 1024;

/// Joins the link data frames of one acpmux message. The link splits a
/// write above 256 KiB into several frames (PROTOCOL.md "Link"), so a
/// prompt carrying an image arrives in pieces; a message is complete when
/// the bytes so far parse as one JSON value.
#[derive(Default)]
pub struct MessageAssembler {
    pending: Vec<u8>,
}

impl MessageAssembler {
    /// The complete message, or None while more frames are needed.
    pub fn push(&mut self, bytes: &[u8]) -> Result<Option<String>, Refusal> {
        self.pending.extend_from_slice(bytes);
        if self.pending.len() > MAXIMUM_ACPMUX_MESSAGE_BYTES {
            return Err(Refusal::new("too_large", "acpmux message exceeds 32 MiB"));
        }
        match serde_json::from_slice::<serde::de::IgnoredAny>(&self.pending) {
            Ok(_) => {
                let text = String::from_utf8(std::mem::take(&mut self.pending))
                    .map_err(|_| Refusal::new("bad_request", "acpmux frames are UTF-8 JSON"))?;
                Ok(Some(text))
            }
            Err(error) if error.is_eof() => Ok(None),
            Err(_) => Err(Refusal::new("bad_request", "acpmux frames are UTF-8 JSON")),
        }
    }
}

fn is_loopback_host(host: &str) -> bool {
    let host = host.trim_start_matches('[').trim_end_matches(']');
    host == "localhost" || host.parse::<std::net::IpAddr>().is_ok_and(|ip| ip.is_loopback())
}

/// A file the Mac couldn't reach: `unreadable` when the file is there but cmux may not read it
/// (permissions, macOS privacy: EACCES, EPERM), so the phone never calls it gone; else
/// `not_found` with `missing`.
pub(crate) fn file_io_refusal(error: &std::io::Error, missing: &str) -> Refusal {
    let denied = error.kind() == std::io::ErrorKind::PermissionDenied
        || matches!(error.raw_os_error(), Some(code) if code == libc::EACCES || code == libc::EPERM);
    if denied {
        Refusal::new("unreadable", "cmux on this Mac can't read this file")
    } else {
        Refusal::new("not_found", missing)
    }
}

/// Resolve `requested` inside one of `roots`; symlinks may not escape.
pub fn confine(roots: &[PathBuf], requested: &Path) -> Result<PathBuf, Refusal> {
    if roots.is_empty() {
        return Err(Refusal::new("forbidden", "no workspace roots are shared"));
    }
    if !requested.is_absolute() {
        return Err(Refusal::new("bad_request", "path must be absolute"));
    }
    let resolved =
        std::fs::canonicalize(requested).map_err(|error| file_io_refusal(&error, "no such file"))?;
    let inside = roots
        .iter()
        .filter_map(|root| std::fs::canonicalize(root).ok())
        .any(|root| resolved.starts_with(&root));
    if !inside {
        return Err(Refusal::new("forbidden", "path is outside the workspace roots"));
    }
    Ok(resolved)
}

/// The open file's real path (`F_GETPATH`) must still be inside a root.
#[cfg(target_vendor = "apple")]
fn confine_open(roots: &[PathBuf], file: &tokio::fs::File) -> Result<(), Refusal> {
    use std::os::fd::AsRawFd;
    let mut buffer = vec![0u8; libc::PATH_MAX as usize];
    // SAFETY: the descriptor is open for the duration of the call and the buffer
    // holds PATH_MAX bytes, as F_GETPATH requires.
    let ok = unsafe { libc::fcntl(file.as_raw_fd(), libc::F_GETPATH, buffer.as_mut_ptr()) } != -1;
    if !ok {
        return Err(Refusal::new("forbidden", "cannot check the opened file"));
    }
    let end = buffer.iter().position(|&b| b == 0).unwrap_or(buffer.len());
    let opened = PathBuf::from(String::from_utf8_lossy(&buffer[..end]).into_owned());
    let inside = roots
        .iter()
        .filter_map(|root| std::fs::canonicalize(root).ok())
        .any(|root| opened.starts_with(&root));
    if inside { Ok(()) } else { Err(Refusal::new("forbidden", "path is outside the workspace roots")) }
}

/// Elsewhere hostd does not run (it serves Macs); the path check before the open stands alone.
#[cfg(not(target_vendor = "apple"))]
fn confine_open(_roots: &[PathBuf], _file: &tokio::fs::File) -> Result<(), Refusal> {
    Ok(())
}

/// The workspace folders `file` reads as they are: the folders of the tabs the
/// Mac's daemon lists, the same folders the app shares for agent chats
/// (`_acpmux/workspace_roots_set`, agentcwd). A folder that is `/`, the home
/// folder or any ancestor of it is dropped, as acpmux drops it: a tab in `~`
/// must not open `~/.ssh` to a machine peer, and a phone reads beyond these
/// folders through `folders::confine_file`, which keeps macOS's guarded folders
/// unprompted. A tab's folder is its shell's last reported cwd (OSC 7), which
/// any output can set, so a folder inside a credential or settings tree of home
/// ([`SENSITIVE_HOME_TREES`]) is dropped too.
pub fn shareable_workspace_folders(folders: Vec<PathBuf>, home: &Path) -> Vec<PathBuf> {
    let mut out: Vec<PathBuf> = Vec::new();
    for folder in folders {
        let sensitive = SENSITIVE_HOME_TREES.iter().any(|tree| folder.starts_with(home.join(tree)));
        if !home.starts_with(&folder) && !sensitive && !out.contains(&folder) {
            out.push(folder);
        }
    }
    out
}

/// Folders of home that are never shared as workspace folders with a machine peer, nor
/// anything inside them: keys, credentials, app data and settings (PR #22555 review). A
/// phone reads them like any other file of the Mac (T45).
pub const SENSITIVE_HOME_TREES: &[&str] =
    &[".ssh", ".gnupg", ".aws", ".azure", ".kube", ".docker", ".config", ".password-store", "Library"];

/// `path` resolved and spelled as the filesystem stores it (on macOS, `F_GETPATH`:
/// the stored case and Unicode form), as acpmux's `fs_spelling` compares roots, so a
/// tab whose shell spelled home `/users/ME` is still home. None when it can't be opened.
pub fn stored_spelling(path: &Path) -> Option<PathBuf> {
    let canonical = std::fs::canonicalize(path).ok()?;
    #[cfg(target_vendor = "apple")]
    {
        use std::os::fd::AsRawFd;
        let file = std::fs::File::open(&canonical).ok()?;
        let mut buffer = vec![0u8; libc::PATH_MAX as usize];
        // SAFETY: F_GETPATH writes at most PATH_MAX bytes into `buffer`, which holds
        // PATH_MAX bytes, for a descriptor this function owns.
        if unsafe { libc::fcntl(file.as_raw_fd(), libc::F_GETPATH, buffer.as_mut_ptr()) } != -1 {
            let end = buffer.iter().position(|&b| b == 0).unwrap_or(buffer.len());
            return Some(PathBuf::from(String::from_utf8_lossy(&buffer[..end]).into_owned()));
        }
    }
    Some(canonical)
}

/// Where a `file` request points, before it is opened: the resolved path, the roots its open
/// descriptor is checked against, and whether the phone's folder scope (`whole_mac`) took it
/// instead of a root. For a `phone` (its scope given), a path inside a protected folder that
/// does not open is `privacy` before anything else looks at it, a tab's or Chat Folder's too,
/// and a tab folder inside one is never opened to spell it. `tabs` is the daemon's answer
/// (the tab folders), awaited only when the Chat Folders do not hold the file.
pub(crate) async fn file_target(
    config: &ServiceConfig,
    requested: &str,
    phone: Option<&crate::folders::Scope>,
    whole_mac: bool,
    tabs: impl std::future::Future<Output = Result<Vec<PathBuf>, Refusal>>,
) -> Result<(PathBuf, Vec<PathBuf>, bool), Refusal> {
    if let Some(scope) = phone {
        crate::folders::phone_may_open(scope, requested)?;
    }
    let (resolved, roots, scoped) = match confine(&config.file_roots, Path::new(requested)) {
        Ok(resolved) => (resolved, config.file_roots.clone(), false),
        Err(refusal) if refusal.code == "forbidden" => match phone {
            // Any file the app can open without asking (folders::confine_file).
            Some(scope) if whole_mac => (crate::folders::confine_file(scope, requested)?, Vec::new(), true),
            _ => {
                // No home folder or no daemon answer: only the Chat Folders (the refusal stands).
                let home = match phone {
                    Some(scope) => scope.home.clone(),
                    None => match std::env::var_os("HOME").filter(|h| !h.is_empty()) {
                        Some(home) => PathBuf::from(home),
                        None => return Err(refusal),
                    },
                };
                let mut folders = tabs.await.unwrap_or_default();
                if let Some(scope) = phone {
                    folders.retain(|folder| scope.closed(folder).is_none());
                }
                let roots = shared_file_roots(&config.file_roots, folders, &home);
                (confine(&roots, Path::new(requested))?, roots, false)
            }
        },
        Err(refusal) => return Err(refusal),
    };
    if let Some(scope) = phone {
        crate::folders::phone_may_open_resolved(scope, &resolved)?;
    }
    Ok((resolved, roots, scoped))
}

/// A phone's `file` target when this Mac's home folder is unknown (no `folders::Scope`): only a
/// file inside the Chat Folders, as a phone read before the protected-folder check; nothing else
/// opens (without a home folder no tab folder is shared either, [`shared_file_roots`]).
pub(crate) fn unscoped_phone_target(
    config: &ServiceConfig,
    requested: &str,
) -> Result<(PathBuf, Vec<PathBuf>, bool), Refusal> {
    let resolved = confine(&config.file_roots, Path::new(requested))?;
    Ok((resolved, config.file_roots.clone(), false))
}

/// `CMUX_MOBILE_FILE_ROOTS` (the Chat Folders) and the shareable workspace folders. Without a
/// home folder that resolves, no workspace folder is shared (one might be home).
pub fn shared_file_roots(file_roots: &[PathBuf], folders: Vec<PathBuf>, home: &Path) -> Vec<PathBuf> {
    let mut roots = file_roots.to_vec();
    let Some(home) = stored_spelling(home) else { return roots };
    let folders = folders.iter().filter_map(|f| stored_spelling(f)).collect();
    for folder in shareable_workspace_folders(folders, &home) {
        if !roots.contains(&folder) {
            roots.push(folder);
        }
    }
    roots
}

/// `file`: stream one regular file of any size, then close with `eof`. The Chat Folders and
/// then the Mac's workspace folders as they are now are read as they are; with `whole_mac` (a
/// phone whose person left Let iPhones Browse Folders on) any other file of this Mac too. A
/// `phone` never opens a file inside a folder macOS guards that the app may not open without
/// asking (no Full Disk Access, no grant of its own), whatever shares it: that is `privacy`
/// (`folders::phone_may_open`), so a phone never waits on a prompt on the Mac. A machine peer
/// keeps its rules. With no home folder (no folder scope) a phone reads the Chat Folders only, as
/// before ([`unscoped_phone_target`]). `file-preview` prepends metadata from the same open
/// descriptor before streaming those bytes.
async fn file(
    config: &ServiceConfig,
    args: &Value,
    sender: &ChannelSender,
    preview_metadata: bool,
    phone: bool,
    whole_mac: bool,
) -> Result<(), Refusal> {
    let requested = args
        .get("path")
        .and_then(Value::as_str)
        .ok_or_else(|| Refusal::new("bad_request", "missing path"))?;
    // No home folder (the scope is unavailable): the Chat Folders only, below.
    let phone_scope = if phone { crate::folders::Scope::current_async().await.ok() } else { None };
    let (resolved, roots, scoped) = if phone && phone_scope.is_none() {
        unscoped_phone_target(config, requested)?
    } else {
        // The tab folders, one daemon answer shared by the reads of a page (`tab_folders`).
        let tabs = crate::tab_folders::for_file_read(config.daemon_socket());
        file_target(config, requested, phone_scope.as_ref(), whole_mac, tabs).await?
    };
    // Non-blocking, so a FIFO inside a root cannot hold the open; the checks below
    // refuse anything that is not a regular file.
    let file = tokio::fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NONBLOCK)
        .open(&resolved)
        .await
        .map_err(|error| file_io_refusal(&error, "cannot open"))?;
    // A path component swapped for a symlink between the check and the open would
    // escape the roots: check again where the open descriptor really points.
    if !scoped {
        confine_open(&roots, &file)?;
    }
    if let Some(scope) = &phone_scope {
        crate::folders::confirm_opened(scope, &file)?;
    }
    let metadata = file.metadata().await.map_err(|_| Refusal::new("not_found", "cannot stat"))?;
    if !metadata.is_file() {
        return Err(Refusal::new("bad_request", "not a regular file"));
    }
    // A distinct service keeps old hosts' raw file bytes from being mistaken for
    // metadata. Read the size from this descriptor, after all confinement checks,
    // so the phone can check free storage before accepting the file's contents.
    // The header also says when the file was last modified and which bytes follow: a phone may
    // ask for a part (a first screen, the rest after a link drop, a seek in a video) or for no
    // bytes at all (is my copy still this file?); `file_range`. `file` stays the whole file.
    let modified = crate::file_range::modified_millis(&metadata);
    let tag = crate::file_range::tag(&metadata);
    let range = if preview_metadata {
        crate::file_range::Range::of_tagged(args, metadata.len(), modified, Some(&tag))
    } else {
        crate::file_range::Range::whole(metadata.len())
    };
    if preview_metadata
        && sender.send(Bytes::from(range.header_tagged(metadata.len(), modified, Some(&tag)))).await.is_err()
    {
        return Ok(());
    }
    let mut file = file;
    if range.start > 0 {
        use tokio::io::AsyncSeekExt as _;
        file.seek(std::io::SeekFrom::Start(range.start))
            .await
            .map_err(|e| Refusal::new("io", e.to_string()))?;
    }
    // Any size streams (Leo: "arbitrarily large files of any type"): one buffer at a time,
    // each send waiting for room in the channel's bounded queue, so memory stays bounded
    // whatever the file's size. The read stops at the size the file had when it was
    // opened, so a file that keeps growing (a log) still ends.
    let mut file = file.take(range.count);
    let mut buffer = vec![0u8; 64 * 1024];
    loop {
        let read = file.read(&mut buffer).await.map_err(|e| Refusal::new("io", e.to_string()))?;
        if read == 0 {
            return Ok(());
        }
        if sender.send(Bytes::copy_from_slice(&buffer[..read])).await.is_err() {
            return Ok(());
        }
    }
}

/// A file name a phone sent, made safe for a folder of this Mac: no path
/// separators, control characters or leading dots, at most 120 bytes; an
/// empty result is `attachment`.
pub fn safe_file_name(name: &str) -> String {
    let base = name.rsplit(['/', '\\']).next().unwrap_or_default();
    let mapped: String =
        base.chars().map(|c| if c.is_control() || matches!(c, ':' | '/' | '\\') { '_' } else { c }).collect();
    let trimmed = mapped.trim().trim_start_matches(['.', ' ']);
    let mut out = String::new();
    for c in trimmed.chars() {
        if out.len() + c.len_utf8() > 120 {
            break;
        }
        out.push(c);
    }
    if out.is_empty() { "attachment".into() } else { out }
}

/// The folders of the tabs the daemon lists (`list-workspaces`), canonical.
pub(crate) async fn daemon_folders(config: &ServiceConfig) -> Result<Vec<PathBuf>, Refusal> {
    daemon_folders_at(config.daemon_socket()).await
}

/// [`daemon_folders`] of the daemon at `socket`.
pub(crate) async fn daemon_folders_at(socket: PathBuf) -> Result<Vec<PathBuf>, Refusal> {
    let reply = list_workspaces(&socket).await?;
    // Canonicalizing every tab's folder touches the disk: off the runtime's workers.
    tokio::task::spawn_blocking(move || folders_in(&reply))
        .await
        .map_err(|_| Refusal::new("unavailable", "the folder check stopped"))
}

/// The tab folders in a `list-workspaces` reply, canonical.
fn folders_in(reply: &Value) -> Vec<PathBuf> {
    let data = reply.get("data").unwrap_or(reply);
    let mut folders = Vec::new();
    let empty = Vec::new();
    let list = |value: &Value, key: &str| value.get(key).and_then(Value::as_array).unwrap_or(&empty).clone();
    for workspace in list(data, "workspaces") {
        for screen in list(&workspace, "screens") {
            for pane in list(&screen, "panes") {
                for tab in list(&pane, "tabs") {
                    if let Some(cwd) = tab.get("cwd").and_then(Value::as_str)
                        && cwd.starts_with('/')
                        && let Ok(folder) = std::fs::canonicalize(cwd)
                        && !folders.contains(&folder)
                    {
                        folders.push(folder);
                    }
                }
            }
        }
    }
    folders
}

/// The address of every browser tab in a `list-workspaces` reply.
pub fn browser_urls_in(reply: &Value) -> Vec<String> {
    let data = reply.get("data").unwrap_or(reply);
    let empty = Vec::new();
    let list = |value: &Value, key: &str| value.get(key).and_then(Value::as_array).unwrap_or(&empty).clone();
    let mut urls = Vec::new();
    for workspace in list(data, "workspaces") {
        for screen in list(&workspace, "screens") {
            for pane in list(&screen, "panes") {
                for tab in list(&pane, "tabs") {
                    if tab.get("kind").and_then(Value::as_str) == Some("browser")
                        && let Some(url) = tab.get("url").and_then(Value::as_str)
                        && !url.is_empty()
                        && !urls.iter().any(|u| u == url)
                    {
                        urls.push(url.to_owned());
                    }
                }
            }
        }
    }
    urls
}

/// What the Mac shares and what its browser tabs show, for a machine peer's
/// `browser` address checks (`browser_policy.rs`; a phone's tab loads any address), from one
/// `list-workspaces` answer. No answer (or no home folder): only the Chat
/// Folders, and no Mac pages.
impl crate::browser_policy::MacPages for ServiceConfig {
    fn view(&self) -> futures_util::future::BoxFuture<'_, crate::browser_policy::MacView> {
        Box::pin(async move {
            let reply = list_workspaces(&self.daemon_socket()).await.ok();
            let browser_urls = reply.as_ref().map(browser_urls_in).unwrap_or_default();
            let roots = match std::env::var_os("HOME").filter(|h| !h.is_empty()) {
                Some(home) => {
                    let folders = reply.as_ref().map(folders_in).unwrap_or_default();
                    shared_file_roots(&self.file_roots, folders, Path::new(&home))
                }
                None => self.file_roots.clone(),
            };
            crate::browser_policy::MacView { roots, browser_urls }
        })
    }
}

/// The `list-workspaces` a phone's `surface` stream is checked against. Page tabs read as their
/// record (`conversation.page`) only for a client that negotiated `page-tabs-v1`; without it every
/// page tab reads `browser`. It asks as a remote client (site_data.rs `tabs_query`): the stream is
/// the phone's, so a phone tab in an incognito workspace is not listed to it.
const SURFACE_TABS_QUERY: &[u8] = b"{\"cmd\":\"set-client-info\",\"id\":\"cmux-mobile-surface-hello\",\"name\":\"cmux-mobile-host\",\"kind\":\"cli\",\"remote\":true,\"device_id\":\"cmux-mobile-host-surface\",\"capabilities\":[\"conversation-tabs-v1\",\"page-tabs-v1\"]}\n{\"cmd\":\"list-workspaces\",\"id\":\"cmux-mobile-surface\"}\n";

/// A phone tab is one this Mac's daemon lists now (`list-workspaces`); no
/// answer streams nothing.
impl crate::surface::SurfaceTabs for ServiceConfig {
    fn is_phone_tab(&self, surface: u64) -> futures_util::future::BoxFuture<'_, bool> {
        Box::pin(async move {
            daemon_query(&self.daemon_socket(), SURFACE_TABS_QUERY, "cmux-mobile-surface")
                .await
                .is_ok_and(|reply| crate::surface::phone_tab_in(&reply, surface))
        })
    }
}

/// The daemon at `path`'s `list-workspaces` reply (at most 5 s).
async fn list_workspaces(path: &Path) -> Result<Value, Refusal> {
    daemon_query(path, b"{\"cmd\":\"list-workspaces\",\"id\":\"cmux-mobile-upload\"}\n", "cmux-mobile-upload")
        .await
}

/// A `new-tab` that names its pane: it opens in that pane's folder (`with_pane_folder`).
fn opens_in_pane(line: &[u8]) -> bool {
    serde_json::from_slice::<Value>(line).is_ok_and(|v| {
        v.get("cmd").and_then(Value::as_str) == Some("new-tab")
            && v.get("pane").and_then(Value::as_u64).is_some()
    })
}

/// Which cached views a machine peer's side request needs (`machine_policy::ownership`).
/// Ordinary keystrokes bypass this worker; a cold workspace/group lookup cannot hold terminal
/// input.
fn side_requirements(line: &[u8]) -> Option<(bool, bool, bool)> {
    use crate::machine_policy::Ownership;
    match crate::machine_policy::ownership(line) {
        Some(Ownership::PersonalWorkspace { .. }) => Some((true, false, false)),
        Some(Ownership::PinnedWorkspaceTile { .. }) => Some((false, false, true)),
        Some(Ownership::OwnGroup { .. }) => Some((true, true, false)),
        Some(Ownership::PlaceWorkspace { group, .. }) => Some((true, group.is_some(), false)),
        Some(Ownership::DocumentWorkspaceItem { .. }) => Some((true, false, false)),
        None => opens_in_pane(line).then_some((true, false, false)),
    }
}

/// Confirm a machine peer's objects against the live cache; a missing/invalid snapshot never
/// grants access. Snapshot refresh runs separately from keystroke forwarding.
fn owned_check(cache: &crate::workspace_cache::WorkspaceCache, line: &[u8], verdict: Verdict) -> Verdict {
    use crate::machine_policy::{
        Ownership, is_pinned_workspace_tile, lists_workspace, not_owned, ownership, owns_group,
        owns_personal_workspace, registry_id,
    };
    let Some(what) = ownership(line) else { return verdict };
    let tree = cache.tree();
    let owned = match &what {
        Ownership::PersonalWorkspace { session, key } => {
            tree.as_ref().is_some_and(|reply| owns_personal_workspace(reply, session, key))
        }
        Ownership::PinnedWorkspaceTile { item } => {
            cache.layout().as_ref().is_some_and(|reply| is_pinned_workspace_tile(reply, item))
        }
        Ownership::OwnGroup { group } => tree.as_ref().is_some_and(|tree| {
            registry_id(tree).is_some_and(|registry| {
                cache.personal().as_ref().is_some_and(|personal| owns_group(personal, registry, group))
            })
        }),
        Ownership::DocumentWorkspaceItem { session, workspace } => tree.as_ref().is_some_and(|tree| {
            registry_id(tree) == Some(session.as_str()) && lists_workspace(tree, workspace)
        }),
        Ownership::PlaceWorkspace { workspace, group } => tree.as_ref().is_some_and(|tree| {
            lists_workspace(tree, workspace)
                && match (group, registry_id(tree)) {
                    (None, _) => true,
                    (Some(group), Some(registry)) => cache
                        .personal()
                        .as_ref()
                        .is_some_and(|personal| owns_group(personal, registry, group)),
                    (Some(_), None) => false,
                }
        }),
    };
    if owned { verdict } else { Verdict::Refuse(not_owned(line, &what)) }
}

/// One request on a fresh connection to the daemon socket, its reply (`id` matched).
async fn daemon_query(path: &Path, request: &[u8], id: &str) -> Result<Value, Refusal> {
    let unavailable = |e: &dyn std::fmt::Display| Refusal::new("unavailable", format!("cmux-tui: {e}"));
    let read = async {
        let socket = UnixStream::connect(&path).await.map_err(|e| unavailable(&e))?;
        let (read, mut write) = socket.into_split();
        write.write_all(request).await.map_err(|e| unavailable(&e))?;
        let mut reader = BufReader::new(read);
        loop {
            let mut line = Vec::new();
            if reader.read_until(b'\n', &mut line).await.map_err(|e| unavailable(&e))? == 0 {
                return Err(unavailable(&"closed"));
            }
            let Ok(value) = serde_json::from_slice::<Value>(&line) else { continue };
            if value.get("id").and_then(Value::as_str) == Some(id) {
                return Ok(value);
            }
        }
    };
    tokio::time::timeout(std::time::Duration::from_secs(5), read)
        .await
        .map_err(|_| unavailable(&"timed out"))?
}

/// The folder a phone's new terminal in `pane` opens in when the phone names none, chosen as
/// the Mac's own new tab would: the folder of the pane's active tab, else another tab of that
/// pane, else of its workspace. None for no such tab, a folder that is gone, `/`, the
/// home folder or a folder above it (the daemon's default, home, then stands).
pub fn pane_folder(reply: &Value, pane: u64, home: Option<&Path>) -> Option<String> {
    let data = reply.get("data").unwrap_or(reply);
    let empty = Vec::new();
    let list = |value: &Value, key: &str| value.get(key).and_then(Value::as_array).unwrap_or(&empty).clone();
    let cwd = |tab: &Value| {
        tab.get("cwd").and_then(Value::as_str).filter(|c| c.starts_with('/')).map(str::to_owned)
    };
    for workspace in list(data, "workspaces") {
        let panes: Vec<Value> = list(&workspace, "screens").iter().flat_map(|s| list(s, "panes")).collect();
        let Some(target) = panes.iter().find(|p| p.get("id").and_then(Value::as_u64) == Some(pane)) else {
            continue;
        };
        let tabs = list(target, "tabs");
        let active =
            target.get("active_tab").and_then(Value::as_u64).and_then(|i| tabs.get(usize::try_from(i).ok()?));
        let chosen = active
            .and_then(cwd)
            .or_else(|| tabs.iter().find_map(cwd))
            .or_else(|| panes.iter().flat_map(|p| list(p, "tabs")).find_map(|t| cwd(&t)))?;
        let folder = std::fs::canonicalize(&chosen).ok().filter(|f| f.is_dir())?;
        if folder.parent().is_none() || home.is_some_and(|h| h.starts_with(&folder)) {
            return None;
        }
        return folder.to_str().map(str::to_owned);
    }
    None
}

/// A phone's `new-tab` that names no `cwd` gets the Mac's choice of folder for `pane`
/// ([`pane_folder`]); any other line passes as is.
fn with_pane_folder(reply: Option<&Value>, line: Vec<u8>) -> Vec<u8> {
    let Ok(Value::Object(mut object)) = serde_json::from_slice::<Value>(&line) else { return line };
    if object.get("cmd").and_then(Value::as_str) != Some("new-tab") || object.contains_key("cwd") {
        return line;
    }
    let Some(pane) = object.get("pane").and_then(Value::as_u64) else { return line };
    let Some(reply) = reply else { return line };
    let home = std::env::var_os("HOME").and_then(|h| std::fs::canonicalize(h).ok());
    let Some(folder) = pane_folder(reply, pane, home.as_deref()) else { return line };
    object.insert("cwd".into(), Value::String(folder));
    serde_json::to_vec(&Value::Object(object)).unwrap_or(line)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A reply in one frame past tungstenite's default 16 MiB frame limit reads whole: an older
    /// acpmux sends its whole watch list so (24.8 MB on one Mac, 2026-11-06), and the push
    /// watcher dropped it and asked again about every minute.
    #[tokio::test]
    async fn the_acpmux_socket_takes_a_frame_past_16_mib() {
        use futures_util::{SinkExt as _, StreamExt as _};
        use tokio_tungstenite::tungstenite::Message as WsMessage;
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = format!("ws://{}/", listener.local_addr().unwrap());
        let reply = "x".repeat(20 << 20);
        let sent = reply.clone();
        let server = tokio::spawn(async move {
            let (stream, _) = listener.accept().await.unwrap();
            let limits = tokio_tungstenite::tungstenite::protocol::WebSocketConfig::default()
                .max_message_size(Some(ACPMUX_MAX_MESSAGE_BYTES))
                .max_frame_size(Some(ACPMUX_MAX_MESSAGE_BYTES));
            let mut socket = tokio_tungstenite::accept_async_with_config(stream, Some(limits)).await.unwrap();
            socket.send(WsMessage::Text(sent.into())).await.unwrap();
            // Held open until the client has read the frame.
            let _ = socket.next().await;
        });
        let target = AcpmuxTarget::Fixed { url, token: None };
        let mut socket = connect_acpmux_as(&target, None).await.unwrap();
        let read = socket.next().await.expect("a frame").expect("read whole, not refused for its size");
        assert_eq!(read.into_text().unwrap().len(), reply.len());
        drop(socket);
        server.await.unwrap();
    }

    /// RFD 0082 path 5: acpmux closing its WebSocket with 1012 (a take-over) ends the phone's
    /// channel as `restarting`, so the phone redials at once and asks its reads again; any other
    /// close stays an ordinary end.
    #[test]
    fn a_restart_close_is_told_apart_from_other_closes() {
        use tokio_tungstenite::tungstenite::protocol::CloseFrame;
        use tokio_tungstenite::tungstenite::protocol::frame::coding::CloseCode;
        let close = |code| CloseFrame { code, reason: "update".into() };
        assert!(restart_close(Some(&close(CloseCode::Restart))));
        assert!(restart_close(Some(&close(CloseCode::from(1012)))));
        assert!(!restart_close(Some(&close(CloseCode::Normal))));
        assert!(!restart_close(Some(&close(CloseCode::Away))));
        assert!(!restart_close(None));
        assert_eq!(RESTARTING, "restarting");
    }

    /// A phone's file in a tab folder (and Chat Folder) inside Documents, while the app has no
    /// Documents grant and no Full Disk Access, was opened: macOS asked the person on the Mac and
    /// the preview waited for the click. It is `privacy`, kind named, before anything opens it;
    /// with the grant it is read; a machine peer keeps its rules.
    #[tokio::test]
    async fn a_phone_file_in_a_protected_tab_folder_is_privacy_not_a_prompt() {
        let base = tempfile::Builder::new().prefix("home-").tempdir().unwrap();
        let home = stored_spelling(base.path()).unwrap();
        let project = home.join("Documents/project");
        std::fs::create_dir_all(&project).unwrap();
        std::fs::write(project.join("notes.md"), b"x").unwrap();
        let config = ServiceConfig {
            tui_socket_dir: home.clone(),
            default_session: "main".into(),
            default_socket: Some(home.join("gone.sock")),
            file_roots: vec![project.clone()],
            acpmux: AcpmuxTarget::Fixed { url: "ws://127.0.0.1:1".into(), token: None },
            pairing: None,
            agent_tab_host: None,
            uploads_dir: home.join("uploads"),
            chief_socket: None,
            browser: crate::browser::BrowserConfig::default(),
            surface: Default::default(),
        };
        let scope = |documents: bool| {
            crate::folders::Scope::probe(home.clone(), false, move |service| {
                documents && service == "kTCCServiceSystemPolicyDocumentsFolder"
            })
        };
        let file = project.join("notes.md");
        let requested = file.to_str().unwrap();
        let tabs = || async { Ok(vec![project.clone()]) };
        for whole_mac in [true, false] {
            let refused = file_target(&config, requested, Some(&scope(false)), whole_mac, tabs())
                .await
                .expect_err("privacy");
            assert_eq!(refused.code, "privacy");
            assert!(refused.reason.contains("Documents"), "{}", refused.reason);
            let (resolved, _, _) =
                file_target(&config, requested, Some(&scope(true)), whole_mac, tabs()).await.unwrap();
            assert_eq!(resolved, file);
        }
        // Only a tab there (no Chat Folder): the same.
        let tab_only = ServiceConfig { file_roots: Vec::new(), ..config.clone() };
        let refused =
            file_target(&tab_only, requested, Some(&scope(false)), false, tabs()).await.expect_err("privacy");
        assert_eq!(refused.code, "privacy");
        let (resolved, _, scoped) = file_target(&config, requested, None, false, tabs()).await.unwrap();
        assert_eq!((resolved, scoped), (file.clone(), false));
        // No home folder (no scope): a Chat Folder's file still reads, nothing else opens.
        let (resolved, roots, scoped) = unscoped_phone_target(&config, requested).unwrap();
        assert_eq!((resolved, roots, scoped), (file, vec![project.clone()], false));
        let outside = home.join("elsewhere.txt");
        std::fs::write(&outside, b"x").unwrap();
        assert_eq!(
            unscoped_phone_target(&config, outside.to_str().unwrap()).expect_err("outside").code,
            "forbidden"
        );
    }

    /// The daemon down: only the Chat Folders are shared and no Mac page loads.
    #[tokio::test]
    async fn with_no_daemon_the_browser_checks_fail_closed() {
        use crate::browser_policy::MacPages;
        let base = tempfile::tempdir().unwrap();
        let chat = base.path().join("chat");
        std::fs::create_dir_all(&chat).unwrap();
        let config = ServiceConfig {
            tui_socket_dir: base.path().to_path_buf(),
            default_session: "main".into(),
            default_socket: Some(base.path().join("gone.sock")),
            file_roots: vec![chat.clone()],
            acpmux: AcpmuxTarget::Fixed { url: "ws://127.0.0.1:1".into(), token: None },
            pairing: None,
            agent_tab_host: None,
            uploads_dir: base.path().join("uploads"),
            chief_socket: None,
            browser: crate::browser::BrowserConfig::default(),
            surface: Default::default(),
        };
        let view = config.view().await;
        assert!(view.browser_urls.is_empty());
        assert_eq!(view.roots, vec![chat]);
    }

    #[test]
    fn the_macs_browser_tabs_are_listed() {
        let reply = serde_json::json!({"ok": true, "data": {"workspaces": [{"screens": [{"panes": [
            {"tabs": [{"surface": 9, "kind": "browser", "url": "file:///Users/me/a%20b.html"},
                      {"surface": 10, "kind": "pty", "url": "https://not-a-browser.example/", "cwd": "/Users/me"},
                      {"surface": 11, "kind": "browser", "url": ""}]},
            {"tabs": [{"surface": 12, "kind": "browser", "url": "https://cmux.com/"},
                      {"surface": 13, "kind": "browser", "url": "https://cmux.com/"}]}]}]}]}});
        assert_eq!(
            browser_urls_in(&reply),
            vec!["file:///Users/me/a%20b.html".to_owned(), "https://cmux.com/".into()]
        );
        assert!(browser_urls_in(&serde_json::json!({"ok": false})).is_empty());
    }

    /// The forwarding loop uses the cached tree and does no socket I/O.
    #[test]
    fn a_phones_new_tab_line_gets_the_macs_folder() {
        let base = tempfile::tempdir().unwrap();
        let project = std::fs::canonicalize(base.path()).unwrap().join("project");
        std::fs::create_dir_all(&project).unwrap();
        let reply = serde_json::json!({"data": {"workspaces": [{"screens": [{"panes": [
            {"id": 3, "active_tab": 0, "tabs": [{"cwd": project}]}]}]}]}});
        let line = with_pane_folder(
            Some(&reply),
            br#"{"id":1,"cmd":"new-tab","pane":3,"cols":80,"rows":24}"#.to_vec(),
        );
        let sent: Value = serde_json::from_slice(&line).unwrap();
        assert_eq!(sent["cwd"].as_str(), project.to_str());
        let own = br#"{"id":2,"cmd":"new-tab","pane":3,"cwd":"/x"}"#.to_vec();
        assert_eq!(with_pane_folder(Some(&reply), own.clone()), own);
        let other = br#"{"id":3,"cmd":"select-tab","surface":1}"#.to_vec();
        assert_eq!(with_pane_folder(Some(&reply), other.clone()), other);
    }

    #[test]
    fn a_phones_new_terminal_opens_in_its_panes_folder() {
        let base = tempfile::tempdir().unwrap();
        let root = std::fs::canonicalize(base.path()).unwrap();
        let (project, other) = (root.join("project"), root.join("other"));
        std::fs::create_dir_all(&project).unwrap();
        std::fs::create_dir_all(&other).unwrap();
        let reply = serde_json::json!({"data": {"workspaces": [{"screens": [{"panes": [
            {"id": 7, "active_tab": 1, "tabs": [{"cwd": other}, {"cwd": project}]},
            {"id": 8, "active_tab": 0, "tabs": [{"kind": "browser"}]},
            {"id": 9, "active_tab": 0, "tabs": [{"cwd": "/"}]},
        ]}]}]}});
        let at = |pane| pane_folder(&reply, pane, Some(&root.join("home")));
        // The active tab's folder; a pane without one takes the workspace's.
        assert_eq!(at(7).as_deref(), project.to_str());
        assert_eq!(at(8).as_deref(), other.to_str());
        // Never `/` or home (or above): the daemon's default stands.
        assert_eq!(at(9), None);
        assert_eq!(pane_folder(&reply, 7, Some(&project.join("me"))), None);
        // An unknown pane: nothing.
        assert_eq!(at(42), None);
    }

    #[test]
    fn browser_tabs_are_a_capability_only_with_a_browser_host() {
        let mut config = crate::config::ServiceConfig {
            tui_socket_dir: std::path::PathBuf::from("/tmp"),
            default_session: "main".into(),
            default_socket: None,
            file_roots: Vec::new(),
            acpmux: crate::config::AcpmuxTarget::Fixed { url: "ws://127.0.0.1:1".into(), token: None },
            pairing: None,
            agent_tab_host: None,
            uploads_dir: std::path::PathBuf::from("/tmp"),
            chief_socket: None,
            browser: crate::browser::BrowserConfig::default(),
            surface: Default::default(),
        };
        assert_eq!(
            capabilities(&config),
            [
                "removal-v1",
                "file-preview-v1",
                "localhost-forward-v1",
                "cloud-directory-v1",
                "cloud-acpmux-v1",
                "needs-you-v1",
                "appearance-v1",
                DAEMON_DEFLATE_STREAM,
                cmux_mobile_link::stream_zstd::NAME
            ]
        );
        let launcher: crate::browser::Launcher = std::sync::Arc::new(|_| {
            Box::pin(async { Err::<crate::browser::RunningHost, _>("none".to_owned()) })
        });
        config.browser = crate::browser::BrowserConfig::new(Some(launcher), 1);
        assert_eq!(
            capabilities(&config),
            [
                "removal-v1",
                "file-preview-v1",
                "localhost-forward-v1",
                "cloud-directory-v1",
                "cloud-acpmux-v1",
                "needs-you-v1",
                "appearance-v1",
                DAEMON_DEFLATE_STREAM,
                cmux_mobile_link::stream_zstd::NAME,
                BROWSER_STREAM,
                BROWSER_VIDEO_TRACK,
                BROWSER_PREVIEW
            ]
        );
    }

    fn cloud_link(machine: &str, team: &str, owner: bool, status: &str, ran: bool) -> control::CloudLink {
        control::CloudLink {
            machine_id: machine.into(),
            team_id: team.into(),
            name: format!("{machine} box"),
            socket: Some("/tmp/cloud.sock".into()),
            owner,
            status: status.into(),
            ran,
        }
    }

    #[test]
    fn cloud_directory_says_paid_status_and_ran_and_never_a_socket_or_owner() {
        let mut asleep = cloud_link("m2", "t", true, "paused", true);
        asleep.socket = None;
        let snapshot = control::CloudLinks {
            paid: true,
            desktops: true,
            links: vec![
                cloud_link("m1", "t", true, "running", true),
                asleep,
                // Not owned: never listed.
                cloud_link("m3", "t", false, "running", true),
                // Listed twice: ambiguous, never listed.
                cloud_link("m4", "t", true, "running", true),
                cloud_link("m4", "t", true, "paused", true),
                // A status word the phone cannot read becomes unknown.
                cloud_link("m5", "t", true, "Run ning/../", false),
            ],
        };
        let reply = cloud_directory_reply(snapshot);
        assert_eq!(
            reply,
            serde_json::json!({"paid": true, "desktops": true, "machines": [
                {"machine_id": "m1", "team_id": "t", "name": "m1 box", "status": "running", "ran": true, "linked": true},
                {"machine_id": "m2", "team_id": "t", "name": "m2 box", "status": "paused", "ran": true, "linked": false},
                {"machine_id": "m5", "team_id": "t", "name": "m5 box", "status": "unknown", "ran": false, "linked": true},
            ]})
        );
        let text = reply.to_string();
        assert!(!text.contains("socket") && !text.contains("cloud.sock") && !text.contains("owner"));
        // An older app's snapshot: not paid, nothing has run.
        assert_eq!(
            cloud_directory_reply(control::CloudLinks::default()),
            serde_json::json!({"paid": false, "desktops": false, "machines": []})
        );
    }

    #[test]
    fn only_one_owned_link_is_a_cloud_machine_the_phone_may_reach() {
        let owned = || cloud_link("m", "t", true, "running", true);
        assert_eq!(owned_cloud_link(vec![owned()], "m", "t").unwrap(), owned());
        for links in [
            vec![],
            vec![cloud_link("m", "t", false, "running", true)],
            vec![owned(), owned()],
            vec![cloud_link("m", "other", true, "running", true)],
        ] {
            assert_eq!(owned_cloud_link(links, "m", "t").unwrap_err().code, "forbidden");
        }
    }

    #[test]
    fn surface_streams_cloud_desktops_only_with_a_surface_source() {
        let launcher: crate::browser::Launcher = std::sync::Arc::new(|_| {
            Box::pin(async { Err::<crate::browser::RunningHost, _>("none".to_owned()) })
        });
        let mut config = crate::config::ServiceConfig {
            tui_socket_dir: std::path::PathBuf::from("/tmp"),
            default_session: "main".into(),
            default_socket: None,
            file_roots: Vec::new(),
            acpmux: crate::config::AcpmuxTarget::Fixed { url: "ws://127.0.0.1:1".into(), token: None },
            pairing: None,
            agent_tab_host: None,
            uploads_dir: std::path::PathBuf::from("/tmp"),
            chief_socket: None,
            browser: crate::browser::BrowserConfig::default(),
            surface: Default::default(),
        };
        assert!(!capabilities(&config).contains(&CLOUD_DESKTOP));
        config.surface = crate::surface::SurfaceConfig::new(Some(launcher), 1);
        assert!(capabilities(&config).ends_with(&[SURFACE_STREAM, CLOUD_DESKTOP]));
        // A Mac whose app cannot stream simulators still streams Cloud desktops, and never says
        // `surface-stream-v1` (its phone would wait on a simulator that never opens).
        config.surface = config.surface.clone().without_simulators();
        assert!(!capabilities(&config).contains(&SURFACE_STREAM));
        assert!(capabilities(&config).ends_with(&[CLOUD_DESKTOP]));
    }

    #[test]
    fn upload_names_are_safe() {
        assert_eq!(safe_file_name("photo.jpg"), "photo.jpg");
        assert_eq!(safe_file_name("../../etc/passwd"), "passwd");
        assert_eq!(safe_file_name("a\\b.txt"), "b.txt");
        assert_eq!(safe_file_name(".bashrc"), "bashrc");
        assert_eq!(safe_file_name("..."), "attachment");
        assert_eq!(safe_file_name("a\nb:c"), "a_b_c");
        assert_eq!(safe_file_name(""), "attachment");
        assert!(safe_file_name(&"é".repeat(200)).len() <= 120);
    }

    /// T45: one flag from `serve()` picks the daemon filter. A machine link keeps
    /// the refusals a phone had before T45; a phone link gets none of them.
    #[test]
    fn t45_a_machine_link_keeps_the_old_refusals_and_a_phone_link_gets_none() {
        let lines = [
            br#"{"id":1,"cmd":"run","argv":["sh","-c","id"]}"#.as_slice(),
            br#"{"id":1,"cmd":"shutdown-daemon"}"#,
            br#"{"id":1,"cmd":"new-tab","pane":1,"argv":["/bin/sh"]}"#,
            br#"{"id":1,"cmd":"split","cwd":"/"}"#,
            br#"{"id":1,"cmd":"new-browser-tab","pane":2,"url":"file:///etc/hosts"}"#,
            br#"{"id":1,"cmd":"set-personal-workspace","session_id":"s","workspace_key":"k","theme":"x"}"#,
            br#"{"id":1,"cmd":"notification-reply","notification":1,"text":"y","surface":3}"#,
            br#"{"protocol":"cmux.protocol/2","type":"request","id":"r","operation":"pane.run","params":{},"idempotency_key":"k"}"#,
        ];
        let machine = daemon_line_policy(true, "peer-1", Some("install:mac".into()));
        let phone = daemon_line_policy(false, "peer-1", Some("install:mac".into()));
        assert!(matches!(machine, LinePolicy::Machine(_)) && matches!(phone, LinePolicy::Daemon(_)));
        for line in lines {
            let text = String::from_utf8_lossy(line);
            assert!(matches!(machine.evaluate(line).0, Verdict::Refuse(_)), "a machine sent {text}");
            assert!(!matches!(phone.evaluate(line).0, Verdict::Refuse(_)), "a phone was refused {text}");
        }
        // Identity stays refused on both.
        for line in [
            br#"{"id":1,"cmd":"client-hello","role":"main"}"#.as_slice(),
            br#"{"id":1,"cmd":"conversation-agent-token"}"#,
        ] {
            assert!(matches!(machine.evaluate(line).0, Verdict::Refuse(_)));
            assert!(matches!(phone.evaluate(line).0, Verdict::Refuse(_)));
        }
    }

    #[test]
    fn acpmux_messages_are_joined() {
        let mut assembler = MessageAssembler::default();
        assert_eq!(assembler.push(br#"{"jsonrpc":"2.0","params":{"a":"#).unwrap(), None);
        assert_eq!(
            assembler.push(br#""xy"}}"#).unwrap().as_deref(),
            Some(r#"{"jsonrpc":"2.0","params":{"a":"xy"}}"#)
        );
        assert_eq!(assembler.push(br#"{"b":1}"#).unwrap().as_deref(), Some(r#"{"b":1}"#));
        assert_eq!(assembler.push(b"not json").unwrap_err().code, "bad_request");
    }

    #[tokio::test]
    async fn cloud_handshake_refuses_old_daemons_before_sending_mobile_commands() {
        for (caps, allowed) in [
            (serde_json::json!([]), false),
            (serde_json::json!(["agent-session-tabs-v1"]), false),
            (serde_json::json!(["cloud-mobile-chat-v1"]), true),
        ] {
            let replies = format!(
                "{}\n{}\n",
                serde_json::json!({"id":"cloud-mobile-identify","ok":true,"data":{"capabilities":caps}}),
                serde_json::json!({"id":"cloud-mobile-host","ok":true})
            );
            let mut read = std::io::Cursor::new(replies.into_bytes());
            let mut write = Vec::new();
            let result = cloud_mobile_handshake(&mut read, &mut write).await;
            assert_eq!(result.is_ok(), allowed);
            let commands: Vec<Value> = String::from_utf8(write)
                .unwrap()
                .lines()
                .map(|line| serde_json::from_str(line).unwrap())
                .collect();
            assert_eq!(commands[0]["cmd"], "identify");
            assert_eq!(commands.len(), if allowed { 2 } else { 1 });
            if allowed {
                assert_eq!(commands[1]["capabilities"][0], "cloud-mobile-chat-v1");
            }
        }
    }

    /// T45: the `surface` stream's tab check asks as a remote client, before its `list-workspaces`.
    #[test]
    fn the_surface_tab_check_asks_as_a_remote_client() {
        let lines: Vec<Value> = std::str::from_utf8(SURFACE_TABS_QUERY)
            .unwrap()
            .lines()
            .map(|line| serde_json::from_str(line).unwrap())
            .collect();
        assert_eq!(lines[0]["cmd"], "set-client-info");
        assert_eq!(lines[0]["remote"], true);
        assert!(lines[0]["device_id"].is_string());
        assert_eq!(lines[1]["cmd"], "list-workspaces");
    }

    #[tokio::test]
    async fn cloud_native_line_preserves_partial_data_when_read_is_cancelled() {
        let (mut writer, reader) = tokio::io::duplex(64);
        writer.write_all(b"{\"id\":1").await.unwrap();
        let mut reader = BufReader::new(reader);
        let mut partial = Vec::new();
        assert!(
            tokio::time::timeout(Duration::from_millis(5), read_cloud_line(&mut reader, &mut partial),)
                .await
                .is_err()
        );
        assert_eq!(partial, br#"{"id":1"#);
        writer.write_all(b"}\n").await.unwrap();
        assert_eq!(read_cloud_line(&mut reader, &mut partial).await.unwrap(), br#"{"id":1}"#);
    }

    #[tokio::test]
    async fn cloud_native_line_rejects_oversize_before_newline() {
        let (mut writer, reader) = tokio::io::duplex(MAX_CLOUD_NATIVE_LINE + 16);
        writer.write_all(&vec![b'x'; MAX_CLOUD_NATIVE_LINE + 1]).await.unwrap();
        let mut reader = BufReader::new(reader);
        let mut partial = Vec::new();
        assert_eq!(read_cloud_line(&mut reader, &mut partial).await.unwrap_err().code, "bad_request");
    }

    #[test]
    fn session_names() {
        assert!(valid_session_name("main"));
        assert!(valid_session_name("dev-1.x"));
        assert!(!valid_session_name("../x"));
        assert!(!valid_session_name(".hidden"));
        assert!(!valid_session_name(""));
    }

    #[tokio::test]
    async fn a_fifo_inside_a_root_is_refused_without_blocking() {
        let root = tempfile::tempdir().unwrap();
        let fifo = root.path().join("pipe");
        let c = std::ffi::CString::new(fifo.to_str().unwrap()).unwrap();
        // SAFETY: a valid NUL-terminated path and mode.
        assert_eq!(unsafe { libc::mkfifo(c.as_ptr(), 0o600) }, 0);
        let resolved = confine(&[root.path().to_path_buf()], &fifo).unwrap();
        let mut options = tokio::fs::OpenOptions::new();
        options.read(true).custom_flags(libc::O_NONBLOCK);
        let open = options.open(&resolved);
        let file = tokio::time::timeout(std::time::Duration::from_secs(2), open)
            .await
            .expect("open blocked")
            .unwrap();
        assert!(!file.metadata().await.unwrap().is_file());
    }

    #[test]
    fn workspace_folders_share_projects_never_home_or_above() {
        // Full verify D9: the phone's chat edits files in its workspace folder,
        // which the Mac shares with phones (agentcwd); home and its ancestors never.
        let home = Path::new("/Users/me");
        let folders = vec![
            PathBuf::from("/Users/me/code/app"),
            PathBuf::from("/Users/me"),
            PathBuf::from("/Users"),
            PathBuf::from("/"),
            PathBuf::from("/tmp/scratch"),
            PathBuf::from("/Users/me/code/app"),
            // A cwd any output can set (OSC 7) inside credential trees: never shared.
            PathBuf::from("/Users/me/.ssh"),
            PathBuf::from("/Users/me/Library/Keychains"),
            PathBuf::from("/Users/me/.config/gh"),
        ];
        assert_eq!(
            shareable_workspace_folders(folders, home),
            vec![PathBuf::from("/Users/me/code/app"), PathBuf::from("/tmp/scratch")]
        );
    }

    #[test]
    fn a_file_in_a_workspace_folder_is_inside_the_shared_roots() {
        let project = tempfile::tempdir().unwrap();
        std::fs::write(project.path().join("README.md"), "r").unwrap();
        let home = tempfile::tempdir().unwrap();
        let roots = shared_file_roots(
            &[],
            vec![project.path().to_path_buf(), home.path().to_path_buf()],
            home.path(),
        );
        assert!(confine(&roots, &project.path().join("README.md")).is_ok());
        assert_eq!(roots.len(), 1, "home is never a root: {roots:?}");
        // A home that doesn't resolve shares no workspace folder at all.
        let gone = home.path().join("missing");
        assert!(shared_file_roots(&[], vec![project.path().to_path_buf()], &gone).is_empty());
    }

    #[test]
    fn confine_keeps_reads_inside_roots() {
        let root = tempfile::tempdir().unwrap();
        let outside = tempfile::tempdir().unwrap();
        std::fs::write(root.path().join("a.txt"), "a").unwrap();
        std::fs::write(outside.path().join("secret"), "s").unwrap();
        std::os::unix::fs::symlink(outside.path().join("secret"), root.path().join("link")).unwrap();
        let roots = vec![root.path().to_path_buf()];
        assert!(confine(&roots, &root.path().join("a.txt")).is_ok());
        assert_eq!(confine(&roots, &root.path().join("link")).unwrap_err().code, "forbidden");
        assert_eq!(confine(&roots, &root.path().join("../x")).unwrap_err().code, "not_found");
        assert_eq!(confine(&roots, Path::new("a.txt")).unwrap_err().code, "bad_request");
        assert_eq!(confine(&[], &root.path().join("a.txt")).unwrap_err().code, "forbidden");
    }

    /// A file cmux may not read (permissions, macOS privacy) is `unreadable`, never `not_found`:
    /// the phone said "proof.html isn't on the Mac anymore" for a file that was there.
    #[test]
    fn a_file_the_mac_may_not_read_is_unreadable_not_missing() {
        use std::io::{Error, ErrorKind};
        let denied = file_io_refusal(&Error::from_raw_os_error(libc::EACCES), "cannot open");
        assert_eq!(denied.code, "unreadable");
        assert_eq!(file_io_refusal(&Error::from_raw_os_error(libc::EPERM), "cannot open").code, "unreadable");
        assert_eq!(file_io_refusal(&Error::from(ErrorKind::PermissionDenied), "x").code, "unreadable");
        let missing = file_io_refusal(&Error::from_raw_os_error(libc::ENOENT), "no such file");
        assert_eq!((missing.code, missing.reason.as_str()), ("not_found", "no such file"));

        // Through `confine`: a file under a folder nobody may enter (root reads anything, so not as root).
        // SAFETY: geteuid has no preconditions.
        if unsafe { libc::geteuid() } == 0 {
            return;
        }
        use std::os::unix::fs::PermissionsExt as _;
        let root = tempfile::tempdir().unwrap();
        let locked = root.path().join("locked");
        std::fs::create_dir(&locked).unwrap();
        std::fs::write(locked.join("proof.html"), "<p>").unwrap();
        std::fs::set_permissions(&locked, std::fs::Permissions::from_mode(0o000)).unwrap();
        let refused = confine(&[root.path().to_path_buf()], &locked.join("proof.html"));
        std::fs::set_permissions(&locked, std::fs::Permissions::from_mode(0o755)).unwrap();
        assert_eq!(refused.unwrap_err().code, "unreadable");
    }
}

#[cfg(test)]
mod session_exposure_queue_tests {
    use super::*;

    #[test]
    fn an_unresolved_request_gets_its_own_id_back() {
        let request =
            r#"{"jsonrpc":"2.0","id":"put-1","method":"_acpmux/file_put_begin","params":{"sessionId":"s"}}"#;
        let reply: Value = serde_json::from_str(&unresolved_reply(request, false)).unwrap();
        assert_eq!(reply["id"], "put-1");
        assert_eq!(reply["error"]["code"], -32602);
        assert!(reply["error"].get("data").is_none(), "a slow service is not called an unknown chat");
        let gone: Value = serde_json::from_str(&unresolved_reply(request, true)).unwrap();
        assert_eq!(gone["error"]["message"], reply["error"]["message"]);
        assert_eq!(gone["error"]["data"]["reason"], SESSION_UNKNOWN);
    }

    #[test]
    fn only_acpmuxs_not_found_for_a_session_is_an_unknown_chat() {
        assert!(is_unknown_session(&serde_json::json!({"code":-32002,"message":"no session matches \"s\""})));
        assert!(!is_unknown_session(&serde_json::json!({"code":-32002,"message":"no peer \"far\""})));
        assert!(!is_unknown_session(
            &serde_json::json!({"code":-32602,"message":"no session matches \"s\""})
        ));
        assert!(!is_unknown_session(&serde_json::json!({"code":-32603,"message":"busy"})));
    }

    #[test]
    fn an_unresolved_batch_gets_one_error_per_request() {
        let reply: Value = serde_json::from_str(&unresolved_reply(
            r#"[{"jsonrpc":"2.0","id":7,"method":"session/load","params":{"sessionId":"s"}},
               {"jsonrpc":"2.0","method":"session/cancel","params":{"sessionId":"s"}},
               {"jsonrpc":"2.0","id":"r","result":{}}]"#,
            false,
        ))
        .unwrap();
        let ids: Vec<Value> = reply.as_array().unwrap().iter().map(|e| e["id"].clone()).collect();
        assert_eq!(ids, vec![serde_json::json!(7)]);
    }

    #[test]
    fn an_unreadable_message_still_gets_an_error() {
        let reply: Value = serde_json::from_str(&unresolved_reply("not json", false)).unwrap();
        assert!(reply["id"].is_null());
        assert_eq!(reply["error"]["code"], -32602);
    }

    const CHAT: &str = "00000000-0000-7000-8000-000000000001";

    #[test]
    fn queued_daemon_command_and_reply_use_current_policy() {
        let (tx, rx) = tokio::sync::watch::channel(crate::control::SessionExposure::default());
        let request = serde_json::json!({"id":"queued","cmd":"new-conversation-tab",
            "agent_session":{"session":CHAT}})
        .to_string()
        .into_bytes();
        let reply = serde_json::json!({"id":"list","data":{"tabs":[
            {"id":"hidden","agent_session":{"session":CHAT}}, {"id":"terminal"}
        ]}})
        .to_string()
        .into_bytes();
        assert!(daemon_exposure_refusal(&request, Some(&rx)).is_none());
        assert!(
            String::from_utf8(exposed_daemon_line(reply.clone(), Some(&rx)).unwrap())
                .unwrap()
                .contains("hidden")
        );
        // The side worker/reply queue was waiting while the person revoked this chat.
        tx.send_replace(crate::control::SessionExposure {
            configured: true,
            blocked: [CHAT.to_owned()].into_iter().collect(),
            ..crate::control::SessionExposure::default()
        });
        let refused: Value =
            serde_json::from_slice(&daemon_exposure_refusal(&request, Some(&rx)).unwrap()).unwrap();
        assert_eq!(refused["id"], "queued");
        let filtered: Value =
            serde_json::from_slice(&exposed_daemon_line(reply, Some(&rx)).unwrap()).unwrap();
        assert_eq!(filtered.pointer("/data/tabs").unwrap().as_array().unwrap().len(), 1);
        assert_eq!(filtered["data"]["tabs"][0]["id"], "terminal");
    }

    /// A page of workspace rows, the size and shape `list-workspaces` sends (repeated keys, paths).
    fn page_line(rows: usize) -> Vec<u8> {
        let rows: Vec<Value> = (0..rows)
            .map(|i| {
                serde_json::json!({"id": i, "key": format!("ws-{i}"), "name": format!("Agent step {i} on a long task"),
                    "screens": [{"id": i * 10, "active": true, "panes": [{"id": i * 100, "tabs": [
                        {"surface": i * 1000, "kind": "pty", "cwd": "/Users/me/work/project", "git_branch": "main",
                         "title": "zsh", "terminal_id": format!("term-{i}")}]}]}]})
            })
            .collect();
        let mut line =
            serde_json::json!({"id": "m7", "ok": true, "data": {"workspaces": rows, "next": 64}}).to_string();
        line.push('\n');
        line.into_bytes()
    }

    /// A Chief conversation's newest page as its owner sends it: `count` messages of prose.
    fn chief_page_line(count: usize) -> Vec<u8> {
        let words = [
            "the",
            "build",
            "passed",
            "on",
            "main",
            "and",
            "I",
            "opened",
            "a",
            "pull",
            "request",
            "for",
            "review",
            "tests",
            "fail",
            "in",
            "terminal",
            "workspace",
            "because",
            "of",
            "a",
            "timeout",
        ];
        let messages: Vec<serde_json::Value> = (0..count)
            .map(|index| {
                // Different text per message, so the ratio is not one of a repeated string.
                let text: Vec<&str> = (0..120).map(|word| words[(index * 7 + word * (index % 5 + 1)) % words.len()]).collect();
                serde_json::json!({
                    "id": format!("msg_{:026}", index * 7919), "conversation": "conv_01JCHIEF0000000000000000",
                    "seq": index + 1, "client_msg_id": format!("{:032x}", index * 104_729), "author": "agent_mux",
                    "parts": [{"type": "text", "text": text.join(" ")}], "reactions": [],
                    "created_at": format!("2026-12-10T09:{:02}:07.000Z", index % 60),
                })
            })
            .collect();
        let mut line =
            serde_json::json!({"id": "r3", "ok": true, "data": {"messages": messages}}).to_string();
        line.push('\n');
        line.into_bytes()
    }

    /// The `chief` channel's page for a phone that asked: under a third of its text.
    #[tokio::test]
    async fn a_chief_page_goes_compressed_to_a_phone_that_asked() {
        let line = chief_page_line(50);
        assert!(crate::link_deflate::asked(&serde_json::json!({"compression": "deflate"})));
        let framed = DaemonFraming::Envelopes.frame(line.clone()).await.unwrap();
        assert_eq!(framed[0], crate::link_deflate::MARKER);
        assert!(
            framed.len() * 3 < line.len(),
            "a page of messages deflates: {} of {}",
            framed.len(),
            line.len()
        );
        // A phone that did not ask reads the line as it was.
        assert_eq!(DaemonFraming::Text.frame(line.clone()).await.unwrap(), Bytes::from(line));
    }

    #[tokio::test]
    async fn a_large_daemon_line_goes_as_an_envelope_of_its_text_without_the_newline() {
        use flate2::read::DeflateDecoder;
        use std::io::Read as _;
        let line = page_line(200);
        assert!(line.len() >= crate::link_deflate::DAEMON_MIN_BYTES);
        let framed = envelope_frame(line.clone()).await;
        assert_eq!(framed[0], crate::link_deflate::MARKER);
        let text_len = u32::from_be_bytes(framed[1..5].try_into().unwrap()) as usize;
        assert_eq!(text_len, line.len() - 1, "the newline is not in the envelope");
        let mut back = Vec::new();
        DeflateDecoder::new(&framed[9..]).read_to_end(&mut back).unwrap();
        assert_eq!(back, line[..line.len() - 1]);
        assert!(
            framed.len() * 4 < line.len(),
            "a page of rows deflates well: {} of {}",
            framed.len(),
            line.len()
        );
    }

    #[tokio::test]
    async fn small_lines_lines_of_a_phone_that_did_not_ask_and_non_text_lines_stay_as_they_are() {
        let small = b"{\"id\":\"m1\",\"ok\":true}\n".to_vec();
        assert_eq!(&envelope_frame(small.clone()).await[..], &small[..]);
        let large = page_line(200);
        assert_eq!(&DaemonFraming::Text.frame(large.clone()).await.unwrap()[..], &large[..]);
        let mut binary = vec![0xFF; crate::link_deflate::DAEMON_MIN_BYTES + 10];
        binary.push(b'\n');
        assert_eq!(&envelope_frame(binary.clone()).await[..], &binary[..]);
    }

    #[tokio::test]
    async fn a_terminal_channel_that_asks_gets_every_line_in_one_deflate_stream() {
        use cmux_mobile_link::stream_deflate::{MARKER, StreamDecoder};
        let mut framing = DaemonFraming::asked(&serde_json::json!({"compression": "deflate-stream"}));
        assert!(matches!(framing, DaemonFraming::Stream(Some(_))));
        let mut decoder = StreamDecoder::new();
        let (mut wire_bytes, mut text_bytes) = (0, 0);
        for index in 0..200 {
            // A screen redraw as the daemon sends it: PTY bytes in base64, alike from one to the next.
            let screen = format!(
                "\u{1b}[{};1H\u{1b}[38;5;246m    let value = {index};\u{1b}[0m\u{1b}[K",
                index % 45 + 1
            );
            let data = base64::Engine::encode(&base64::engine::general_purpose::STANDARD, screen);
            let mut line = format!(r#"{{"event":"output","surface":12,"data":"{data}"}}"#).into_bytes();
            line.push(b'\n');
            let frame = framing.frame(line.clone()).await.unwrap();
            assert_eq!(frame[0], MARKER);
            let mut out = Vec::new();
            decoder.feed(&frame, &mut out).unwrap();
            assert_eq!(out, line, "line {index} reads whole from its own frame");
            wire_bytes += frame.len();
            text_bytes += line.len();
        }
        assert!(wire_bytes * 3 < text_bytes, "{wire_bytes} of {text_bytes}");
        // A phone that asks for nothing, or for envelopes, gets what it got before.
        assert!(matches!(DaemonFraming::asked(&serde_json::json!({})), DaemonFraming::Text));
        assert!(matches!(
            DaemonFraming::asked(&serde_json::json!({"compression": "deflate"})),
            DaemonFraming::Envelopes
        ));
    }
}
