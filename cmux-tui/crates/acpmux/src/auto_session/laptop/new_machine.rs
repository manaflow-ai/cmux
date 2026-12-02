//! A Cloud machine for a chat the person moves to the Cloud when they have none.
//!
//! The store never makes a machine: a move to the Cloud picks one the person already owns
//! (`backend/apps/api/src/auto-sessions/machine-pick.ts`) and answers `auto.no_machine` when
//! there is none. So `_acpmux/chat_move` (the app's Move to Cloud, `cmux chat move`,
//! `acp session place --on cloud`) makes one here, the way the app's New Cloud Machine does
//! (`cloud.machine.create` at the chat start size, as `cmux-autocloud`'s start), signed in as the
//! person with the same app token the store's calls use, and moves the chat again.
//!
//! Only for the person's own move: a machine costs money while it runs, and an agent's move
//! still answers `auto.no_machine` (its `cmux chat move` asks the person on a card first).
//!
//! One create at a time, under one idempotency key: a lost answer sent again, or a second move
//! while the first create is under way, never makes a second machine. A machine made here in
//! the last [`REUSE_FOR`] is not made again: the store's next look finds it.

use std::time::{Duration, Instant};

use cmux_cloud_api::auto_sessions::OwnerSignIn;
use cmux_cloud_client::ops::{self, Answer};
use cmux_cloud_wire::{
    CloudMachineCreateOp, CloudMachineCreateParams, CloudMachineOrigin, CloudMachineSize,
};
use tokio::sync::Mutex;

use super::sign_in::AppSignIn;

/// The app's chat start size (cpu, memory MB, disk MB), as `cmux_autocloud::start`.
const CHAT_START_SIZE: (i64, i64, i64) = (4, 16_384, 65_536);
/// How long one create may take to answer.
const CREATE_TIMEOUT: Duration = Duration::from_secs(60);
/// How many times a create whose answer was lost is sent again, under the same key.
const CREATE_TRIES: u32 = 4;
/// How long a machine made here stands for the next move with no machine.
const REUSE_FOR: Duration = Duration::from_secs(15 * 60);

/// The laptop daemon's maker, set once when its Auto loop starts (`laptop::start`). A process
/// runs one laptop daemon, so it is kept here rather than on the hub.
static MAKER: std::sync::OnceLock<MachineMaker> = std::sync::OnceLock::new();

/// Keeps `maker` as this daemon's; a second call is ignored.
pub(super) fn install(maker: MachineMaker) {
    let _ = MAKER.set(maker);
}

/// This daemon's maker: None on a Cloud machine, or before Auto started.
pub fn machine_maker() -> Option<&'static MachineMaker> {
    MAKER.get()
}

/// What was made or is being made.
#[derive(Default)]
struct Made {
    /// The create's idempotency key, kept until it answers a machine or a refusal.
    key: Option<String>,
    /// The machine made, and when.
    machine: Option<(String, Instant)>,
}

/// Makes the person's Cloud machine (see the module docs). A clone of the laptop's sign-in.
pub struct MachineMaker {
    sign_in: AppSignIn,
    made: Mutex<Made>,
}

impl MachineMaker {
    pub(super) fn new(sign_in: AppSignIn) -> MachineMaker {
        MachineMaker { sign_in, made: Mutex::new(Made::default()) }
    }

    /// The machine's id: one made here lately, else a new one. `Err` is a sentence for the
    /// person (not signed in, the plan allows no machine, the Cloud did not answer).
    pub async fn make(&self) -> Result<String, String> {
        let mut made = self.made.lock().await;
        if let Some((id, at)) = &made.machine
            && at.elapsed() < REUSE_FOR
        {
            return Ok(id.clone());
        }
        let signed_in = self.sign_in.sign_in().await?;
        let ua = concat!("acpmux/", env!("CARGO_PKG_VERSION"));
        let (base, http) = cmux_cloud_client::http(
            signed_in.api.trim(),
            Some(signed_in.credential.trim()),
            signed_in.team.as_deref(),
            ua,
            CREATE_TIMEOUT,
        )
        .map_err(|e| format!("the Cloud API client: {e}"))?;
        let key = made.key.get_or_insert_with(cmux_cloud_client::client_key).clone();
        let mut attempt = 0;
        let answer = loop {
            attempt += 1;
            let sent =
                ops::call::<CloudMachineCreateOp>(&http, &base, create_params(), Some(&key), None)
                    .await
                    .and_then(Answer::into_result);
            match sent {
                Err(error) if error.retryable && attempt < CREATE_TRIES => {
                    let wait = error.retry_after.unwrap_or(Duration::from_secs(3));
                    tokio::time::sleep(wait.min(Duration::from_secs(10))).await;
                }
                other => break other,
            }
        };
        match answer {
            Ok(created) => {
                let id = created.machine.id.to_string();
                tracing::info!(machine = %id, "auto session: made a Cloud machine for a move");
                *made = Made { key: None, machine: Some((id.clone(), Instant::now())) };
                Ok(id)
            }
            Err(error) => {
                // A lost answer keeps its key, so the next move sends the same create again.
                if !error.retryable {
                    made.key = None;
                }
                let why = match error.code {
                    Some(code) => format!("{code}: {}", error.message),
                    None => error.message,
                };
                Err(format!("cmux could not make a Cloud machine ({why})"))
            }
        }
    }
}

/// The create's params: the chat start size, and who asked.
fn create_params() -> CloudMachineCreateParams {
    CloudMachineCreateParams {
        name: None,
        size: CloudMachineSize {
            cpu: Some(CHAT_START_SIZE.0),
            memory_mb: Some(CHAT_START_SIZE.1),
            disk_mb: Some(CHAT_START_SIZE.2),
        },
        image: None,
        from_snapshot: None,
        origin: Some(CloudMachineOrigin {
            kind: None,
            label: "cmux Move to Cloud".to_owned(),
            url: None,
            run: None,
            workflow: None,
            lane: None,
        }),
        ttl_seconds: None,
    }
}
