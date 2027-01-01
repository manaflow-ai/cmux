//! `acpmux machine offer-team-host [--withdraw]`: this joined machine offers to serve every
//! member of its team over the hub carrier, or ends that. An offer alone opens nothing: a team
//! admin accepts it and names the key this command prints. Accepted once, the key is apart from
//! its person's other machines for good; a new key pair and a new join (`machine leave`, then
//! `machine join`) make it theirs again.
//!
//! The platform takes an offer only with a proof that this machine owns the key it joined with.
//! The proof is one Noise K message with an empty payload ([`NOISE`]), from the node key to a key
//! the platform makes for this offer alone. That keeps the node key what `hub_carrier.rs` ("The
//! node key in two protocols") allows it to be: a Noise static key under BLAKE2s, and nothing
//! else.
//!
//! The message's prologue names this machine and its team. Both come from this machine's own
//! join record, never from the platform's answer: whoever joined another machine under this
//! machine's public key, and passes their challenge on to it, gets a proof that names this one.
//!
//! An offer is refused inside an agent session ([`may_offer`]). That stops an agent's mistake. It
//! stops no hostile process of the same user: that can read the key and the credential itself.
use super::command_host::PeerCmd;
use crate::host_fingerprint;
use crate::hub_origin::{http_client, origin};
use crate::machine_record::{MachineCredential, copied_here, load_at, safe_id, state_dir};
use anyhow::{Result, anyhow};
use base64::Engine as _;
use base64::engine::general_purpose::STANDARD;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use snow::Builder;
use std::path::Path;

pub(crate) const NOISE: &str = "Noise_K_25519_ChaChaPoly_BLAKE2s";
const PURPOSE: &str = "team host offer";
const PATH: &str = "/v1/machines/credentials/self/team-host";

fn refused(code: &str, message: impl Into<String>) -> anyhow::Error {
    crate::errors::AppError::new(crate::errors::Code::Runtime, code, message.into()).into()
}

/// What the proof is bound to: its purpose, this record's machine and team, and the key proved.
fn prologue(record: &MachineCredential, public: &str) -> String {
    [PURPOSE, &record.machine_id, &record.team_id, public].join("\n")
}

/// The handshake that proves `private` to the key `server`.
fn builder<'a>(
    prologue: &'a str,
    private: &'a [u8; 32],
    server: &'a [u8; 32],
) -> Result<Builder<'a>> {
    Ok(Builder::new(NOISE.parse()?)
        .prologue(prologue.as_bytes())?
        .local_private_key(private)?
        .remote_public_key(server)?)
}

/// The handshake's one message, with no payload: an ephemeral key and a tag.
fn message(builder: Builder<'_>) -> Result<String> {
    let mut message = [0_u8; 48];
    let written = builder.build_initiator()?.write_message(&[], &mut message)?;
    anyhow::ensure!(written == message.len(), "the proof has another length");
    Ok(STANDARD.encode(message))
}

/// The platform's answer to an offer or a withdrawal. It has to name this machine, its team and
/// its key, so what is printed is this machine's own.
#[derive(Debug, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct Offered {
    machine_id: String,
    team_id: String,
    wg_public_key: String,
    offered: bool,
}

/// Offers the machine whose join record is in `home` (the box whose fingerprint is `current`),
/// or withdraws its offer.
async fn offer_at(home: &Path, current: Option<&str>, withdraw: bool) -> Result<Offered> {
    let record = load_at(home)?
        .filter(|record| !record.revoked && record.credential.starts_with("cmm_"))
        .ok_or_else(|| refused("machine.not_joined", "this machine is not joined to a team"))?;
    // The platform chose both ids at the join. A line break in one would move the prologue's lines.
    if [&record.machine_id, &record.team_id].into_iter().any(|id| safe_id(id).is_none()) {
        return Err(refused(
            "machine.record_damaged",
            "this machine's join record is damaged; join it again",
        ));
    }
    // A copied home has the other box's key and credential.
    if copied_here(home, &record, current) || crate::mesh_node_key::serves_copied_key(home) {
        return Err(refused(
            "machine.cloned",
            "this join was copied from another box; join this machine itself first",
        ));
    }
    let (public, proof) = if withdraw {
        (record.wg_public_key.clone(), None)
    } else {
        let challenge = ask(&record, reqwest::Method::POST, &json!({})).await?;
        let server: [u8; 32] = challenge
            .get("serverPublicKey")
            .and_then(Value::as_str)
            .and_then(|key| STANDARD.decode(key).ok())
            .and_then(|key| key.try_into().ok())
            .ok_or_else(|| anyhow!("the platform's challenge has no usable key"))?;
        let private = crate::mesh_node_key::read_noise_static(home)?;
        let public = crate::mesh_node_key::NodeKeypair::of(&private).public_key_base64();
        let proof = message(builder(&prologue(&record, &public), &private, &server)?)?;
        (public, Some(proof))
    };
    let body = match &proof {
        Some(proof) => json!({"offered": true, "proof": proof}),
        None => json!({"offered": false}),
    };
    let answer = ask(&record, reqwest::Method::PUT, &body).await?;
    let own = Offered {
        machine_id: record.machine_id,
        team_id: record.team_id,
        wg_public_key: public,
        offered: !withdraw,
    };
    // Nothing of another answer is said: a terminal would act on what is in it.
    if !serde_json::from_value::<Offered>(answer).is_ok_and(|answer| answer == own) {
        return Err(refused(
            "platform_answer",
            "the platform answered for another request; run this command again",
        ));
    }
    Ok(own)
}

/// One request with the machine's own credential, to the platform its record names.
async fn ask(record: &MachineCredential, method: reqwest::Method, body: &Value) -> Result<Value> {
    let hub = origin(Some(record.hub_origin.clone()))?;
    let unreachable = || refused("platform_unreachable", "the cmux platform did not answer");
    let response = http_client()?
        .request(method, format!("{hub}{PATH}"))
        .bearer_auth(&record.credential)
        .json(body)
        .send()
        .await
        .map_err(|_| unreachable())?;
    let status = response.status();
    let answer: Value = match response.json().await {
        Ok(answer) => answer,
        // A page of another server, or a platform from before team hosts.
        Err(_) if status == reqwest::StatusCode::NOT_FOUND => {
            json!({"code": "route.not_found"})
        }
        Err(_) => return Err(unreachable()),
    };
    if status.is_success() {
        return Ok(answer);
    }
    let code = answer.get("code").and_then(Value::as_str).unwrap_or_default();
    // The code only: a message may repeat what was sent.
    Err(match code {
        "route.not_found" => {
            refused(code, "the server this machine joined takes no team hosts (it answered 404)")
        }
        "machine.team_host_ineligible" => refused(
            code,
            "only a Linux machine that a person joined themself, and that is no Cloud machine and \
             no guest, can be a team host",
        ),
        "machine.team_host_other_key" => refused(
            code,
            "join this computer again with a new key pair (`acpmux machine leave`, then `acpmux \
             machine join`), then offer it: another machine of yours is on record with a key of \
             this computer",
        ),
        "machine.team_host_unproven" => {
            refused(code, "the platform did not take the proof of this machine's key; try again")
        }
        "machine.revoked" | "machine.unknown" => {
            refused(code, "this machine's join is not valid any more; join it again")
        }
        code if !code.is_empty()
            && code.len() <= 64
            && code.bytes().all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b)) =>
        {
            refused(code, "the cmux platform refused")
        }
        _ => refused("platform_refused", "the cmux platform refused"),
    })
}

/// Whether [`run`] runs `cmd`: the two commands that end or offer a joined machine's place.
pub(crate) fn runs(cmd: &PeerCmd) -> bool {
    matches!(cmd, PeerCmd::Leave { .. } | PeerCmd::OfferTeamHost { .. })
}

/// Runs a command [`runs`] takes; no daemon is asked.
pub(crate) async fn run(cmd: PeerCmd, json_out: bool) -> Result<()> {
    match cmd {
        PeerCmd::Leave { local_only } => crate::cloud_join::leave(local_only, json_out).await,
        PeerCmd::OfferTeamHost { withdraw } => offer_team_host(withdraw, json_out).await,
        _ => Err(anyhow!("this host command runs elsewhere")),
    }
}

/// Whether this process may offer this machine: on Linux, and not from an agent session's
/// environment (as `--send-env`). A withdrawal is always allowed.
fn may_offer(linux: bool, env: impl Fn(&str) -> Option<String>) -> Result<()> {
    if !linux {
        return Err(refused(
            "machine.team_host_ineligible",
            "only a Linux machine can be a team host",
        ));
    }
    if crate::cli_caller::in_session_env(env) {
        return Err(refused(
            "machine.team_host_person",
            "a person offers a machine to its team, not an agent: run this in your own terminal",
        ));
    }
    Ok(())
}

/// `acpmux machine offer-team-host [--withdraw]`.
async fn offer_team_host(withdraw: bool, json_out: bool) -> Result<()> {
    if !withdraw {
        may_offer(cfg!(target_os = "linux"), crate::tool_env::var)?;
    }
    let own = offer_at(&state_dir(), host_fingerprint::current().as_deref(), withdraw).await?;
    if json_out {
        crate::output::print_json(&serde_json::to_value(&own)?);
    } else if withdraw {
        println!(
            "withdrawn: this machine serves its team no more; its key stays apart if an admin had accepted it"
        );
    } else {
        println!(
            "offered to team {}. Nothing is open until a team admin accepts machine {} with this key:\n{}\n\
             Accepting is permanent for this key: your other machines and this one no longer reach \
             each other with it. Sign in here only with an account made for this machine.",
            own.team_id, own.machine_id, own.wg_public_key
        );
    }
    Ok(())
}

#[cfg(all(test, acpmux_tests_cli, unix))]
#[path = "team_host_offer_tests.rs"]
mod tests;
