//! cmux-p2n-dial: the phone-to-nightly-connect probe's headless phone.
//!
//! The probe copies this file into the iOS Rust workspace of the shipped
//! TestFlight build's source commit (`cmux-next-ios/rust/crates/
//! cmux-mobile-host/src/bin/cmux-p2n-dial.rs`), so it dials with that build's
//! own link crates (cmux-mobile-link), the same way the app does:
//!
//!   cmux-p2n-dial --base-url URL --team TEAM --mac MAC_DEVICE_ID
//!                 --state-dir DIR [--transport webrtc|wireguard] < token
//!
//! The account's access token comes on stdin, never in argv or a file. The
//! dial registers a phone device (kept in DIR with its two P-256 keys), checks
//! that the account lists the Mac, dials it, pairs on the `auth` channel (the
//! app's `action: "pair"`), then opens `daemon`: set-client-info + identify,
//! new-workspace, attach-surface, and waits for the surface's first output.
//! It prints `{"event":"pending","device":...}` when the Mac asks about this
//! phone, so the probe can allow that exact device id from the Mac's CLI, and
//! ends with one JSON line: `{"event":"result", ...}`, the stage it reached.
//! It never prints the token or the keys.

use std::io::Read;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use anyhow::{Context, Result, bail};
use bytes::Bytes;
use cmux_mobile_host::pairing::challenge_message;
use cmux_mobile_link::api::{ApiClient, DeviceRegistration};
use cmux_mobile_link::{ChannelEvent, DialOptions, LinkConfig, SignalingClient, TransportKind};
use ring::signature::{ECDSA_P256_SHA256_FIXED_SIGNING, EcdsaKeyPair, KeyPair};
use serde_json::{Value, json};

const AUTH_WAIT: Duration = Duration::from_secs(150);
const DAEMON_WAIT: Duration = Duration::from_secs(15);
const OUTPUT_WAIT: Duration = Duration::from_secs(15);
const MAC_LIST_WAIT: Duration = Duration::from_secs(60);

struct Args {
    base_url: String,
    team: String,
    mac: String,
    state_dir: PathBuf,
    kind: TransportKind,
    name: String,
}

fn parse() -> Result<Args> {
    let mut it = std::env::args().skip(1);
    let (mut base_url, mut team, mut mac, mut state_dir) = (None, None, None, None);
    let mut kind = TransportKind::WebRtc;
    let mut name = "cmux phone-to-nightly probe".to_owned();
    while let Some(flag) = it.next() {
        let mut value = || it.next().with_context(|| format!("{flag} needs a value"));
        match flag.as_str() {
            "--base-url" => base_url = Some(value()?),
            "--team" => team = Some(value()?),
            "--mac" => mac = Some(value()?),
            "--state-dir" => state_dir = Some(PathBuf::from(value()?)),
            "--name" => name = value()?,
            "--transport" => {
                kind = match value()?.as_str() {
                    "webrtc" => TransportKind::WebRtc,
                    "wireguard" => TransportKind::WireGuard,
                    other => bail!("--transport is webrtc or wireguard, not {other}"),
                }
            }
            other => bail!("unknown flag {other}"),
        }
    }
    Ok(Args {
        base_url: base_url.context("--base-url")?,
        team: team.context("--team")?,
        mac: mac.context("--mac")?,
        state_dir: state_dir.context("--state-dir")?,
        kind,
        name,
    })
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

fn event(value: Value) {
    println!("{value}");
}

fn write_private(path: &Path, bytes: &[u8]) -> Result<()> {
    use std::io::Write;
    use std::os::unix::fs::OpenOptionsExt;
    let mut file = std::fs::OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .mode(0o600)
        .open(path)
        .with_context(|| format!("writing {}", path.display()))?;
    file.write_all(bytes)?;
    Ok(())
}

/// A P-256 key kept in `dir/name` (PKCS#8), made on first use.
fn key(dir: &Path, name: &str) -> Result<EcdsaKeyPair> {
    let rng = ring::rand::SystemRandom::new();
    let path = dir.join(name);
    let pkcs8 = match std::fs::read(&path) {
        Ok(bytes) => bytes,
        Err(_) => {
            let made = EcdsaKeyPair::generate_pkcs8(&ECDSA_P256_SHA256_FIXED_SIGNING, &rng)
                .map_err(|_| anyhow::anyhow!("generating {name}"))?;
            write_private(&path, made.as_ref())?;
            made.as_ref().to_vec()
        }
    };
    EcdsaKeyPair::from_pkcs8(&ECDSA_P256_SHA256_FIXED_SIGNING, &pkcs8, &rng)
        .map_err(|_| anyhow::anyhow!("reading {name}"))
}

fn millis(at: Instant) -> u64 {
    at.elapsed().as_millis() as u64
}

/// The run's result so far: printed once, however the run ends.
struct Report {
    started: Instant,
    value: Value,
}

impl Report {
    fn set(&mut self, key: &str, value: Value) {
        self.value[key] = value;
    }
    fn fail(mut self, stage: &str, why: impl std::fmt::Display) -> Result<()> {
        self.value["failed_stage"] = json!(stage);
        self.value["error"] = json!(why.to_string());
        self.value["total_ms"] = json!(millis(self.started));
        event(self.value);
        Ok(())
    }
    fn done(mut self) -> Result<()> {
        self.value["failed_stage"] = json!("");
        self.value["total_ms"] = json!(millis(self.started));
        event(self.value);
        Ok(())
    }
}

/// Reads daemon lines until one satisfies `want`, keeping every line seen.
async fn read_until(
    channel: &mut cmux_mobile_link::Channel,
    buffer: &mut Vec<u8>,
    seen: &mut Vec<Value>,
    wait: Duration,
    want: impl Fn(&Value) -> bool,
) -> Result<Value> {
    let deadline = tokio::time::Instant::now() + wait;
    loop {
        while let Some(end) = buffer.iter().position(|&b| b == b'\n') {
            let line: Vec<u8> = buffer.drain(..=end).collect();
            if let Ok(value) = serde_json::from_slice::<Value>(&line) {
                let hit = want(&value);
                seen.push(value.clone());
                if hit {
                    return Ok(value);
                }
            }
        }
        match tokio::time::timeout_at(deadline, channel.recv()).await {
            Ok(Some(ChannelEvent::Data(bytes))) => buffer.extend_from_slice(&bytes),
            Ok(other) => bail!("daemon channel ended: {other:?}"),
            Err(_) => bail!("no answer within {}s", wait.as_secs()),
        }
    }
}

fn reply_to(id: &'static str) -> impl Fn(&Value) -> bool {
    move |v| v.get("id").and_then(Value::as_str) == Some(id)
}

fn is_ok(v: &Value) -> bool {
    v.get("ok").and_then(Value::as_bool) == Some(true)
}

async fn run(args: Args, token: String) -> Result<()> {
    let mut report = Report {
        started: Instant::now(),
        value: json!({"event": "result", "transport": format!("{:?}", args.kind).to_lowercase(),
                      "mac": args.mac, "listed": false, "auth": "", "identify": "", "projection": ""}),
    };
    std::fs::create_dir_all(&args.state_dir)?;
    let device_path = args.state_dir.join("device");
    let device = match std::fs::read_to_string(&device_path) {
        Ok(kept) if !kept.trim().is_empty() => kept.trim().to_owned(),
        _ => {
            let made = uuid::Uuid::new_v4().to_string();
            write_private(&device_path, made.as_bytes())?;
            made
        }
    };
    report.set("device", json!(device));
    let identity = key(&args.state_dir, "identity.p8")?;
    let approval = key(&args.state_dir, "approval.p8")?;
    let identity_hex = hex(identity.public_key().as_ref());
    let approval_hex = hex(approval.public_key().as_ref());

    let api = ApiClient::new(&args.base_url, &token);
    // As the app does at sign-in; the backend upserts on the device id.
    if let Err(error) = api
        .register_device(&DeviceRegistration {
            device_id: device.clone(),
            kind: "phone".into(),
            model_kind: None,
            name: args.name.clone(),
            team_id: args.team.clone(),
            wg_public_key: None,
            machine_id: None,
            sibling_device_ids: Vec::new(),
        })
        .await
    {
        return report.fail("infra", format!("POST /v1/devices: {error:#}"));
    }
    // The phone's Mac list. The Nightly writes its device id before its host registers with the relay, so the list
    // can trail the id by seconds (run 46084504382 read it 3 s after sign-in and missed the Mac): poll it up to
    // MAC_LIST_WAIT, like the app's own list refresh, before calling the Mac absent.
    let list_started = Instant::now();
    loop {
        match api.macs(&args.team).await {
            Ok(macs) => {
                let mac = macs.iter().find(|m| m.device_id == args.mac);
                let listed = mac.is_some();
                report.set("listed", json!(listed));
                report.set("mac_online", json!(mac.is_some_and(|m| m.online)));
                report.set("macs_listed", json!(macs.len()));
                report.set("mac_list_wait_s", json!(list_started.elapsed().as_secs_f64()));
                if listed {
                    break;
                }
                if list_started.elapsed() >= MAC_LIST_WAIT {
                    let ids: Vec<&str> = macs.iter().map(|m| m.device_id.as_str()).collect();
                    report.set("macs_listed_ids", json!(ids));
                    return report.fail(
                        "pairing",
                        format!(
                            "the account's Mac list (team {}) does not have this Mac within {} s; it lists {:?}",
                            args.team,
                            MAC_LIST_WAIT.as_secs(),
                            ids
                        ),
                    );
                }
            }
            Err(error) => return report.fail("infra", format!("GET macs: {error:#}")),
        }
        tokio::time::sleep(Duration::from_secs(2)).await;
    }

    let dial_started = Instant::now();
    let timeline = cmux_mobile_link::Timeline::starting_at(dial_started);
    let options = DialOptions { input_lane: true, timeline, ..DialOptions::default() };
    let ice = async {
        let servers = api.ice().await.map(|c| c.ice_servers).unwrap_or_default();
        let early = cmux_mobile_link::dial::EarlyTurn::for_dial(
            args.kind,
            &DialOptions { ice_servers: servers.clone(), ..options.clone() },
        );
        (servers, early)
    };
    let signaling = SignalingClient::connect(&args.base_url, &token, &args.team, &device);
    let ((ice_servers, early), signaling) = tokio::join!(ice, signaling);
    let signaling = match signaling {
        Ok(signaling) => signaling,
        Err(error) => return report.fail("carrier", format!("signaling: {error:?}")),
    };
    let options = DialOptions { ice_servers, ..options };
    let connected = match cmux_mobile_link::dial::connect_with_early_turn(
        &signaling,
        &args.mac,
        args.kind,
        &options,
        LinkConfig::default(),
        early,
    )
    .await
    {
        Ok(connected) => connected,
        Err(error) => {
            signaling.close();
            return report.fail("carrier", format!("dial: {error:?}"));
        }
    };
    report.set("connect_ms", json!(millis(dial_started)));
    report.set("path", json!(format!("{:?}", *connected.path.borrow()).to_lowercase()));
    let link = &connected.link;

    // Pairing: the app's `auth` channel.
    let auth_started = Instant::now();
    let outcome = async {
        let mut channel = link
            .open(
                "auth",
                json!({"identityKey": identity_hex, "approvalKey": approval_hex, "name": args.name,
                       "action": "pair", "bundleId": "dev.cmux.app.internal"}),
            )
            .await
            .map_err(|e| format!("open auth: {e:?}"))?;
        let challenge = match tokio::time::timeout(AUTH_WAIT, channel.recv()).await {
            Ok(Some(ChannelEvent::Data(data))) => {
                serde_json::from_slice::<Value>(&data).map_err(|e| format!("challenge: {e}"))?
            }
            Ok(other) => return Err(format!("auth refused: {other:?}")),
            Err(_) => return Err("no challenge".to_owned()),
        };
        let nonce = challenge["challenge"].as_str().ok_or("challenge without nonce")?;
        let mac_id = challenge["mac"].as_str().unwrap_or(&args.mac);
        let message = challenge_message(mac_id, &device, nonce, &identity_hex, &approval_hex, "pair");
        let signature = identity
            .sign(&ring::rand::SystemRandom::new(), &message)
            .map_err(|_| "signing".to_owned())?;
        channel
            .send(Bytes::from(json!({"signature": hex(signature.as_ref())}).to_string()))
            .await
            .map_err(|e| format!("send signature: {e:?}"))?;
        let mut pending = false;
        loop {
            match tokio::time::timeout(AUTH_WAIT, channel.recv()).await {
                Ok(Some(ChannelEvent::Data(data))) => {
                    let reply: Value = serde_json::from_slice(&data).unwrap_or(Value::Null);
                    if reply.get("pending").and_then(Value::as_bool) == Some(true) {
                        pending = true;
                        event(json!({"event": "pending", "device": device}));
                    } else if is_ok(&reply) {
                        return Ok(if pending { "approved" } else { "trusted" });
                    } else {
                        return Err(format!("auth answered {reply}"));
                    }
                }
                Ok(Some(ChannelEvent::Closed(info))) => {
                    return Err(format!("auth refused: {} {}", info.code, info.reason));
                }
                Ok(None) => return Err("auth closed".to_owned()),
                Err(_) => return Err("no auth answer".to_owned()),
            }
        }
    }
    .await;
    report.set("auth_ms", json!(millis(auth_started)));
    match outcome {
        Ok(how) => report.set("auth", json!(how)),
        Err(why) => {
            report.set("auth", json!("refused"));
            link.close("done");
            signaling.close();
            return report.fail("pairing", why);
        }
    }

    // The daemon: the phone's terminal open, as DaemonTerminalSession does.
    let daemon_started = Instant::now();
    let mut channel = match link.open("daemon", json!({})).await {
        Ok(channel) => channel,
        Err(error) => {
            link.close("done");
            signaling.close();
            return report.fail("identify", format!("open daemon: {error:?}"));
        }
    };
    let (mut buffer, mut seen) = (Vec::new(), Vec::new());
    let hello = concat!(
        r#"{"id":"p1","cmd":"set-client-info","name":"cmux phone-to-nightly probe","kind":"ios"}"#,
        "\n",
        r#"{"id":"p2","cmd":"identify"}"#,
        "\n",
    );
    let identify = async {
        channel.send(Bytes::from_static(hello.as_bytes())).await.map_err(|e| anyhow::anyhow!("{e:?}"))?;
        read_until(&mut channel, &mut buffer, &mut seen, DAEMON_WAIT, reply_to("p2")).await
    }
    .await;
    report.set("identify_ms", json!(millis(daemon_started)));
    match identify {
        Ok(reply) if is_ok(&reply) => {
            report.set("identify", json!("ok"));
            let data = &reply["data"];
            report.set(
                "daemon",
                json!({"protocol": data.get("protocol").or_else(|| data.get("protocol_version")),
                       "version": data.get("version"), "server": data.get("server").or_else(|| data.get("name"))}),
            );
        }
        Ok(reply) => {
            report.set("identify", json!("error"));
            channel.close("done", "").await;
            link.close("done");
            signaling.close();
            return report.fail("identify", format!("identify answered {}", reply["error"]));
        }
        Err(error) => {
            report.set("identify", json!("none"));
            link.close("done");
            signaling.close();
            return report.fail("identify", format!("{error:#}"));
        }
    }

    // Terminal projection: a workspace, its surface attached, the first frame.
    let projection_started = Instant::now();
    let projection = async {
        let line = format!("{}\n", json!({"id": "p3", "cmd": "new-workspace", "name": "phone-to-nightly probe"}));
        channel.send(Bytes::from(line)).await.map_err(|e| anyhow::anyhow!("{e:?}"))?;
        let made = read_until(&mut channel, &mut buffer, &mut seen, DAEMON_WAIT, reply_to("p3")).await?;
        if !is_ok(&made) {
            bail!("new-workspace answered {}", made["error"]);
        }
        let workspace = made["data"].get("key").cloned().or_else(|| made["data"].get("workspace").cloned());
        let surface = made["data"]["surface"].clone();
        if surface.is_null() {
            bail!("new-workspace gave no surface");
        }
        let line = format!(
            "{}\n",
            json!({"id": "p4", "cmd": "attach-surface", "surface": surface, "cols": 80, "rows": 24})
        );
        channel.send(Bytes::from(line)).await.map_err(|e| anyhow::anyhow!("{e:?}"))?;
        let attached = read_until(&mut channel, &mut buffer, &mut seen, DAEMON_WAIT, reply_to("p4")).await;
        let first = match &attached {
            Ok(reply) if is_ok(reply) => {
                let target = surface.clone();
                let framed = |v: &Value| {
                    matches!(v.get("event").and_then(Value::as_str), Some("output" | "vt-state"))
                        && v.get("surface") == Some(&target)
                };
                if seen.iter().any(|v| framed(v)) {
                    Ok(())
                } else {
                    read_until(&mut channel, &mut buffer, &mut seen, OUTPUT_WAIT, framed).await.map(|_| ())
                }
            }
            Ok(reply) => Err(anyhow::anyhow!("attach-surface answered {}", reply["error"])),
            Err(error) => Err(anyhow::anyhow!("attach-surface: {error:#}")),
        };
        if let Some(workspace) = workspace {
            let line = format!("{}\n", json!({"id": "p5", "cmd": "close-workspace", "workspace": workspace}));
            let _ = channel.send(Bytes::from(line)).await;
            let _ = read_until(&mut channel, &mut buffer, &mut seen, DAEMON_WAIT, reply_to("p5")).await;
        }
        first
    }
    .await;
    report.set("projection_ms", json!(millis(projection_started)));
    channel.close("done", "").await;
    link.close("done");
    signaling.close();
    match projection {
        Ok(()) => {
            report.set("projection", json!("ok"));
            report.done()
        }
        Err(error) => {
            report.set("projection", json!("fail"));
            report.fail("projection", format!("{error:#}"))
        }
    }
}

#[tokio::main]
async fn main() -> Result<()> {
    let _ = rustls::crypto::ring::default_provider().install_default();
    let args = parse()?;
    let mut token = String::new();
    std::io::stdin().read_to_string(&mut token).context("reading the token from stdin")?;
    let token = token.trim().to_owned();
    if token.is_empty() {
        bail!("no token on stdin");
    }
    run(args, token).await
}
