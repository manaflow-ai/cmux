//! The phone stand-in's mailbox send mode (`cmux-mobile-dial --via-mailbox`).
//!
//! It sends chat `send` items the way the phone does while its Mac sleeps:
//! `cmux-mobile-link`'s `mailbox_client` builds, signs and seals each item to
//! the Mac's box key (checked against the Mac's pinned identity key), and its
//! `Tracker` posts it to `POST /v1/devices/:mac/mailbox` and polls
//! `GET /v1/devices/:mac/mailbox/:id` until the Mac's signed ack (or expiry).
//! No link is opened: this is the path that works with the Mac asleep.
//!
//!   cmux-mobile-dial --via-mailbox --base-url URL --token-file PATH --mac MAC
//!            --phone PHONE_ID --phone-key-file PATH --mac-keys-file PATH
//!            --session SESSION_ID [--text T] [--count N] [--wait SECS] [--summary]
//!   cmux-mobile-dial --new-phone-key
//!   cmux-mobile-dial --mac-keys MAC PRIVATE_HEX PUBLIC_HEX
//!
//! `--phone-key-file` holds `{"privateKey", "publicKey"}` (hex: the 32-byte
//! scalar and the 65-byte X9.63 point), as `--new-phone-key` prints; the Mac
//! trusts it through the control line `{"type":"devices","devices":[{"id":
//! PHONE_ID,"identity_key":publicKey}]}`. `--mac-keys-file` holds what a
//! phone pins at pairing, `{"macKey", "macBoxKey", "macBoxSignature"}`, as
//! `--mac-keys` prints from the identity the Mac is given
//! (`{"type":"mac_identity",...}`).
//!
//! Prints one JSON line per item: its id, the hub's seq, the final state, the
//! milliseconds from the first post to that state (`post_to_final_ms`), the
//! Unix milliseconds the hub took it (`enqueued_unix_ms`) and the dial saw it
//! final (`final_unix_ms`), and the time between (`enqueue_to_final_ms`).
//! `applied` means the Mac's signed ack checked against its pinned identity
//! key (`macKey`); an unsigned or forged outcome is `notconfirmed`.
//! With `--summary` a last line `{"kind":"mailbox_summary",...}` gives the
//! enqueue to applied p50, p95 and max over the applied items, how many were
//! applied, whether the hub's seqs follow send order, and repeated seqs.

use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use anyhow::{Context, Result, anyhow, bail};
use cmux_mobile_link::mailbox_client::{
    Action, ItemSpec, Request, Signer, State, Step, Target, Tracker, build, trusted_box_key,
};
use serde_json::{Value, json};

use crate::pairing::MacIdentity;

/// The phone's identity key, signing as `MacIdentity` does (P-256, raw r || s).
struct PhoneSigner(MacIdentity);

impl Signer for PhoneSigner {
    fn sign(&self, message: &[u8]) -> Result<Vec<u8>, String> {
        let hex = self.0.sign(message).ok_or("signing failed")?;
        crate::seal::unhex(&hex).ok_or_else(|| "not hex".to_owned())
    }
}

pub struct Args {
    pub base_url: String,
    pub token: String,
    pub mac: String,
    pub phone: String,
    pub phone_key: Value,
    pub mac_keys: Value,
    pub session: String,
    pub text: String,
    pub count: usize,
    pub wait: Duration,
    pub summary: bool,
}

/// True when `argv` asks for one of this module's modes.
pub fn wanted(argv: &[String]) -> bool {
    argv.iter().any(|a| matches!(a.as_str(), "--via-mailbox" | "--new-phone-key" | "--mac-keys"))
}

/// A fresh phone identity key, as `--phone-key-file` reads it.
pub fn new_phone_key() -> Result<Value> {
    let secret = crate::seal::random_secret().map_err(|e| anyhow!("{e:?}"))?;
    Ok(json!({
        "privateKey": crate::seal::hex(&secret.to_bytes()),
        "publicKey": crate::seal::point_hex(&secret.public_key()),
    }))
}

/// What a phone pins for `mac` at pairing, from the identity key the Mac runs with.
pub fn mac_keys(mac: &str, private_hex: &str, public_hex: &str) -> Result<Value> {
    let identity = MacIdentity::from_raw(private_hex, public_hex).context("not a P-256 identity key")?;
    let statement = crate::seal::box_key_message(&mac.to_lowercase(), identity.box_public_key());
    Ok(json!({
        "macKey": identity.public_key(),
        "macBoxKey": identity.box_public_key(),
        "macBoxSignature": identity.sign(&statement).context("signing failed")?,
    }))
}

fn read_json(path: &str) -> Result<Value> {
    let text = std::fs::read_to_string(path).with_context(|| format!("reading {path}"))?;
    serde_json::from_str(&text).with_context(|| format!("{path} is not JSON"))
}

/// Parses `argv` (without the program name) for `--via-mailbox`.
pub fn parse(argv: &[String]) -> Result<Args> {
    let mut it = argv.iter();
    let (mut base_url, mut token_file, mut mac, mut phone) = (None, None, None, None);
    let (mut phone_key, mut mac_keys, mut session) = (None, None, None);
    let (mut text, mut count, mut wait) = ("cmux mailbox probe".to_owned(), 1usize, 900u64);
    let mut summary = false;
    while let Some(flag) = it.next() {
        let mut value = || it.next().cloned().with_context(|| format!("{flag} needs a value"));
        match flag.as_str() {
            "--via-mailbox" => {}
            "--base-url" => base_url = Some(value()?),
            "--token-file" => token_file = Some(value()?),
            "--mac" => mac = Some(value()?),
            "--phone" => phone = Some(value()?),
            "--phone-key-file" => phone_key = Some(read_json(&value()?)?),
            "--mac-keys-file" => mac_keys = Some(read_json(&value()?)?),
            "--session" => session = Some(value()?),
            "--text" => text = value()?,
            "--count" => count = value()?.parse()?,
            "--wait" => wait = value()?.parse()?,
            "--summary" => summary = true,
            // The link flags the other mode takes mean nothing here.
            "--team" | "--transport" | "--bytes" | "--pings" => {
                value()?;
            }
            other => bail!("unknown argument {other} for --via-mailbox"),
        }
    }
    let token_file = token_file.context("--token-file is required")?;
    let token = std::fs::read_to_string(&token_file).with_context(|| format!("reading {token_file}"))?;
    if count == 0 {
        bail!("--count is at least 1");
    }
    Ok(Args {
        base_url: base_url.context("--base-url is required")?.trim_end_matches('/').to_owned(),
        token: token.trim().to_owned(),
        mac: mac.context("--mac is required")?,
        phone: phone.context("--phone is required")?,
        phone_key: phone_key.context("--phone-key-file is required")?,
        mac_keys: mac_keys.context("--mac-keys-file is required")?,
        session: session.context("--session is required")?,
        text,
        count,
        wait: Duration::from_secs(wait),
        summary,
    })
}

fn unix_ms() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_millis() as u64).unwrap_or(0)
}

fn field<'a>(value: &'a Value, key: &str) -> Option<&'a str> {
    value.get(key).and_then(Value::as_str)
}

/// The items to send, built and sealed the phone's way, in send order.
pub fn items(args: &Args, now: u64) -> Result<Vec<cmux_mobile_link::mailbox_client::SealedItem>> {
    let box_key = trusted_box_key(
        &args.mac,
        field(&args.mac_keys, "macBoxKey"),
        field(&args.mac_keys, "macBoxSignature"),
        field(&args.mac_keys, "macKey"),
    )?;
    let signer = PhoneSigner(
        MacIdentity::from_raw(
            field(&args.phone_key, "privateKey").context("privateKey")?,
            field(&args.phone_key, "publicKey").context("publicKey")?,
        )
        .context("the phone key is not a P-256 key pair")?,
    );
    (0..args.count)
        .map(|n| {
            let text = if args.count == 1 { args.text.clone() } else { format!("{} {}", args.text, n + 1) };
            let spec = ItemSpec {
                id: uuid::Uuid::new_v4().to_string(),
                mac: args.mac.clone(),
                phone: args.phone.clone(),
                kind: "send".into(),
                target: Target { session_id: Some(args.session.clone()), ..Target::default() },
                action: Action::Text { text, steer: None },
                approval: None,
                nonce: None,
                issued_at: now,
                lifetime_secs: None,
            };
            Ok(build(&spec, &box_key, &signer, now)?)
        })
        .collect()
}

fn state_name(state: &State) -> String {
    match state {
        State::Rejected { reason } => format!("rejected:{reason}"),
        State::Failed { code } => format!("failed:{code}"),
        other => format!("{other:?}").to_lowercase(),
    }
}

async fn send(
    http: &reqwest::Client,
    args: &Args,
    request: &Request,
) -> Result<(u16, String), reqwest::Error> {
    let response = match request {
        Request::Post { path, body } => http
            .post(format!("{}{path}", args.base_url))
            .bearer_auth(&args.token)
            .header("content-type", "application/json")
            .body(body.clone()),
        Request::Poll { path } => http.get(format!("{}{path}", args.base_url)).bearer_auth(&args.token),
    }
    .timeout(Duration::from_secs(20))
    .send()
    .await?;
    let status = response.status().as_u16();
    Ok((status, response.text().await.unwrap_or_default()))
}

/// One item's tracker and when it moved: the hub took it, and it was final.
pub struct Sent {
    pub tracker: Tracker,
    pub enqueued_unix_ms: Option<u64>,
    pub final_unix_ms: Option<u64>,
    pub settled: Option<Duration>,
}

impl Sent {
    /// Marks the times the item's state just reached.
    fn note(&mut self, started: Instant) {
        let now = unix_ms();
        if self.enqueued_unix_ms.is_none() && !matches!(self.tracker.state(), State::Posting) {
            self.enqueued_unix_ms = Some(now);
        }
        if self.settled.is_none() && self.tracker.state().is_final() {
            self.settled = Some(started.elapsed());
            self.final_unix_ms = Some(now);
        }
    }

    fn row(&self) -> Value {
        let enqueue_to_final = match (self.enqueued_unix_ms, self.final_unix_ms) {
            (Some(q), Some(f)) => Some(f.saturating_sub(q)),
            _ => None,
        };
        json!({
            "id": self.tracker.id(),
            "seq": self.tracker.seq(),
            "state": state_name(self.tracker.state()),
            "final": self.tracker.state().is_final(),
            "post_to_final_ms": self.settled.map(|d| d.as_millis() as u64),
            "enqueued_unix_ms": self.enqueued_unix_ms,
            "final_unix_ms": self.final_unix_ms,
            "enqueue_to_final_ms": enqueue_to_final,
        })
    }
}

/// The trackers for `items`, each checking the Mac's signed ack against the
/// pinned identity key (`macKey` in `--mac-keys-file`): without it no outcome
/// would count as applied.
pub fn trackers(args: &Args, now_ms: u64) -> Result<Vec<Sent>> {
    let pinned = field(&args.mac_keys, "macKey").context("macKey")?.to_owned();
    Ok(items(args, now_ms / 1000)?
        .into_iter()
        .map(|item| Sent {
            tracker: Tracker::new(item, Some(pinned.clone()), false, now_ms),
            enqueued_unix_ms: None,
            final_unix_ms: None,
            settled: None,
        })
        .collect())
}

/// Posts every item in order (each post answered before the next, so the hub's
/// seqs follow send order), then polls them all until each is final or `--wait` ends.
pub async fn run(args: &Args) -> Result<Vec<Value>> {
    let http = cmux_mobile_link::api::ApiClient::http_client();
    let started = Instant::now();
    let deadline = started + args.wait;
    let mut sent = trackers(args, unix_ms())?;
    // The posts, in order: a tracker that cannot post yet waits its turn, so a
    // later item never reaches the hub first.
    for item in sent.iter_mut() {
        while matches!(item.tracker.state(), State::Posting) && Instant::now() < deadline {
            match item.tracker.next(unix_ms()) {
                Step::Send(request @ Request::Post { .. }) => match send(&http, args, &request).await {
                    Ok((status, body)) => item.tracker.on_post(status, &body, unix_ms()),
                    Err(_) => item.tracker.on_transport_error(unix_ms()),
                },
                Step::Wait { until_ms } => {
                    tokio::time::sleep(Duration::from_millis(until_ms.saturating_sub(unix_ms()).min(1_000)))
                        .await;
                }
                Step::Send(Request::Poll { .. }) | Step::Done => break,
            }
            item.note(started);
        }
        item.note(started);
    }
    while Instant::now() < deadline {
        let mut soonest: Option<u64> = None;
        for item in sent.iter_mut() {
            if item.settled.is_some() {
                continue;
            }
            match item.tracker.next(unix_ms()) {
                Step::Send(request) => {
                    let answer = send(&http, args, &request).await;
                    match (&request, answer) {
                        (Request::Post { .. }, Ok((status, body))) => {
                            item.tracker.on_post(status, &body, unix_ms());
                        }
                        (Request::Poll { .. }, Ok((status, body))) => {
                            item.tracker.on_poll(status, &body, unix_ms());
                        }
                        (_, Err(_)) => item.tracker.on_transport_error(unix_ms()),
                    }
                    soonest = Some(unix_ms());
                }
                Step::Wait { until_ms } => soonest = Some(soonest.map_or(until_ms, |s| s.min(until_ms))),
                Step::Done => {}
            }
            item.note(started);
        }
        let Some(until) = soonest else { break };
        tokio::time::sleep(Duration::from_millis(until.saturating_sub(unix_ms()).min(1_000))).await;
    }
    Ok(sent.iter().map(Sent::row).collect())
}

/// The nearest-rank percentile `p` (0 to 100) of `sorted`, which is ascending.
pub fn percentile(sorted: &[u64], p: u32) -> Option<u64> {
    if sorted.is_empty() {
        return None;
    }
    let rank = (u64::from(p.min(100)) * sorted.len() as u64).div_ceil(100).max(1);
    sorted.get(rank as usize - 1).copied()
}

/// The `--summary` line over the per-item rows `run` returns.
pub fn summary(rows: &[Value]) -> Value {
    let mut latencies: Vec<u64> = rows
        .iter()
        .filter(|r| r["state"] == "applied")
        .filter_map(|r| r["enqueue_to_final_ms"].as_u64())
        .collect();
    latencies.sort_unstable();
    let seqs: Vec<u64> = rows.iter().filter_map(|r| r["seq"].as_u64()).collect();
    let in_order = seqs.len() == rows.len() && seqs.windows(2).all(|w| w[0] < w[1]);
    let mut unique = seqs.clone();
    unique.sort_unstable();
    unique.dedup();
    json!({
        "kind": "mailbox_summary",
        "items": rows.len(),
        "applied": latencies.len(),
        "not_applied": rows.len() - latencies.len(),
        "seqs_in_order": in_order,
        "repeated_seqs": seqs.len() - unique.len(),
        "enqueue_to_applied_ms": {
            "p50": percentile(&latencies, 50),
            "p95": percentile(&latencies, 95),
            "max": latencies.last(),
        },
    })
}

/// The `--via-mailbox`, `--new-phone-key` and `--mac-keys` entry point. Exits 1
/// when an item did not end applied.
pub async fn main(argv: &[String]) -> Result<()> {
    if argv.iter().any(|a| a == "--new-phone-key") {
        println!("{}", new_phone_key()?);
        return Ok(());
    }
    if let Some(at) = argv.iter().position(|a| a == "--mac-keys") {
        let [mac, private, public] = [1, 2, 3].map(|i| argv.get(at + i).map(String::as_str));
        let (Some(mac), Some(private), Some(public)) = (mac, private, public) else {
            bail!("--mac-keys MAC PRIVATE_HEX PUBLIC_HEX");
        };
        println!("{}", mac_keys(mac, private, public)?);
        return Ok(());
    }
    let args = parse(argv)?;
    let results = run(&args).await?;
    let all_applied = results.iter().all(|r| r["state"] == "applied");
    for result in &results {
        println!("{result}");
    }
    if args.summary {
        println!("{}", summary(&results));
    }
    if !all_applied {
        std::process::exit(1);
    }
    Ok(())
}

#[cfg(test)]
#[path = "dial_mailbox_tests.rs"]
mod tests;
