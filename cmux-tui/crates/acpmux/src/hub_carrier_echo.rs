//! The hub carrier's echo reads (`acpmux machine echo`, RFD 0060 move 4): round trips on one
//! stream of the kept circuit to a machine, and the path that circuit took.

use std::time::{Duration, Instant};

use tokio::io::{AsyncReadExt, AsyncWriteExt};

use super::{CircuitService, HubCarrier, Path};

/// One echo's timings.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct EchoReport {
    /// Opening the stream: a local read-and-write on an open kept circuit plus one round trip
    /// for the answer to its hello, and a new circuit's handshakes first when none was open.
    pub open: Duration,
    /// The echo itself, once the stream was open: one round trip.
    pub round_trip: Duration,
}

/// The most round trips one [`HubCarrier::echo_rounds`] runs: a reading, never a load test.
pub const ECHO_ROUNDS_MAX: usize = 1000;

/// [`HubCarrier::echo_rounds`]' timings: the stream's opening, then each round trip in order.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct EchoRounds {
    /// As [`EchoReport::open`].
    pub open: Duration,
    /// Each round trip on the one stream, in the order they ran; never empty.
    pub round_trips: Vec<Duration>,
    /// The paths the kept circuits to the machine ran on just after, each once and sorted:
    /// `relay`, `iroh`, `punched` or `direct ADDRESS`.
    pub paths: Vec<String>,
}

impl HubCarrier {
    /// One echo through the real path to `daemon`: a stream on its kept circuit (a circuit first,
    /// when none is open) and one round trip on it. A machine from before the echo service
    /// refuses it `service.unknown`; the circuit's liveness ([`Self::link_age`]) is then the
    /// health read.
    pub async fn echo(&self, daemon: &str) -> Result<EchoReport, String> {
        let rounds = self.echo_rounds(daemon, 1).await?;
        let round_trip = rounds
            .round_trips
            .first()
            .copied()
            .ok_or_else(|| "the echo got no answer".to_owned())?;
        Ok(EchoReport { open: rounds.open, round_trip })
    }

    /// [`Self::echo`] `count` times on one stream (at least once, at most [`ECHO_ROUNDS_MAX`]):
    /// the opening once and each round trip after it, one at a time, so a reading of the path's
    /// spread is one stream's, never `count` openings (`acpmux machine echo`, RFD 0060 move 4).
    pub async fn echo_rounds(&self, daemon: &str, count: usize) -> Result<EchoRounds, String> {
        let count = count.clamp(1, ECHO_ROUNDS_MAX);
        let opened = Instant::now();
        let mut stream = self.dial_service(daemon, CircuitService::Echo).await?;
        let open = opened.elapsed();
        let mut round_trips = Vec::with_capacity(count);
        for round in 0..count {
            let seed = open.subsec_nanos() ^ (round as u32).wrapping_mul(0x9e37_79b9);
            let nonce: [u8; 8] = std::array::from_fn(|i| (seed >> (i * 4)) as u8 ^ round as u8);
            let started = Instant::now();
            let answered = tokio::time::timeout(self.timings.handshake, async {
                stream.write_all(&nonce).await.map_err(|e| e.to_string())?;
                let mut back = [0u8; 8];
                stream.read_exact(&mut back).await.map_err(|e| e.to_string())?;
                (back == nonce).then_some(()).ok_or_else(|| "the echo came back changed".to_owned())
            })
            .await
            .map_err(|_| "the machine did not echo in time".to_owned())?;
            answered?;
            round_trips.push(started.elapsed());
        }
        let paths = self
            .kept
            .kept_now()
            .into_iter()
            .filter(|(d, ..)| d == daemon)
            .map(|(_, _, path, _)| match path {
                Path::Relay => "relay".to_owned(),
                Path::Punched => "punched".to_owned(),
                Path::Iroh => "iroh".to_owned(),
                Path::Direct(address) => format!("direct {address}"),
            })
            .collect::<std::collections::BTreeSet<_>>()
            .into_iter()
            .collect();
        Ok(EchoRounds { open, round_trips, paths })
    }
}
