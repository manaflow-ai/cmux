//! A person's act on another of their machines (a message to one of its chats, `cmux remote exec`)
//! while cmux has that machine paused. The machine closed its relay registration as it paused, so
//! a dial finds nobody at the relay and starts nothing: the act asks the platform to start it
//! ([`Tickets::connect_in_use`]). A dial this daemon makes by itself (a link that reconnects, a
//! kept circuit, a probe) never asks, or two machines would keep each other awake.

use super::*;

/// How long an act waits for a machine the platform is starting to be back at the relay. A resume
/// is a few seconds.
const BACK_WITHIN: Duration = Duration::from_secs(30);
/// The wait between two dials of a machine that is starting.
const BACK_LOOK: Duration = Duration::from_millis(250);
/// The platform's code for a machine a person paused, which only their own start resumes.
const PERSON_PAUSED: &str = "cloud.machine.paused";

impl HubCarrier {
    /// A person acts on `daemon`'s machine: start it if cmux paused it. Whether it is starting.
    /// Nothing is asked while a circuit to it is open on `lane`: it runs.
    pub async fn wake(&self, daemon: &str, lane: CircuitLane) -> Result<bool, String> {
        if self.kept_live(daemon, lane) {
            return Ok(false);
        }
        let starting = self.ticket_cache.in_use(daemon).await?;
        if starting {
            tracing::info!("hub carrier: starting a paused machine for a person's act");
        }
        Ok(starting)
    }

    /// [`Self::dial_service_early`] for a person's act: the machine is started if it was paused,
    /// and dialed until it is back at the relay. A machine that a person paused refuses with
    /// `machine.paused`; any other failed ask dials as before.
    pub async fn dial_service_in_use(
        &self,
        daemon: &str,
        service: CircuitService,
        early: &[u8],
    ) -> Result<(HubStream, DialReport), String> {
        let starting = match self.wake(daemon, CircuitLane::of(service)).await {
            Ok(starting) => starting,
            Err(why) if why.contains(PERSON_PAUSED) => {
                return Err("that machine is paused by its owner: start it in cmux, then retry. \
                            (machine.paused)"
                    .into());
            }
            Err(why) => {
                tracing::debug!("hub carrier: could not ask for a machine's start: {why}");
                false
            }
        };
        let until = tokio::time::Instant::now() + BACK_WITHIN;
        loop {
            let dialed = self.dial_service_early(daemon, service, early).await;
            match &dialed {
                Err(why)
                    if starting
                        && why.contains("(carrier.not_serving)")
                        && tokio::time::Instant::now() < until =>
                {
                    tokio::time::sleep(BACK_LOOK).await;
                }
                _ => return dialed,
            }
        }
    }
}
