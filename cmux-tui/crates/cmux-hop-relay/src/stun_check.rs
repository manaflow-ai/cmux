//! `cmux-hop-relay stun-check HOST:PORT`: ask a deployed PoP's control port for
//! this socket's public address, as the direct race does (RFD 0223 regional
//! broker). The check a PoP deploy reads back before its name goes into
//! `CLOUD_POP_STUN`: every try sends one RFC 5389 binding request from one
//! socket and waits for the matching success.

use std::net::SocketAddr;
use std::time::{Duration, Instant};

use anyhow::{Context, anyhow};
use cmux_transport::stun::{TransactionId, binding_request, parse_binding_success};
use tokio::net::UdpSocket;
use tokio::time::timeout;

/// One try: the reflexive address the PoP saw and the round trip, or why not.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Try {
    Answered { reflexive: SocketAddr, rtt: Duration },
    TimedOut,
}

#[derive(Debug, Clone)]
pub struct Report {
    pub target: SocketAddr,
    pub tries: Vec<Try>,
}

impl Report {
    pub fn answered(&self) -> usize {
        self.tries.iter().filter(|t| matches!(t, Try::Answered { .. })).count()
    }

    /// Round trips of the answered tries, sorted.
    fn rtts_ms(&self) -> Vec<f64> {
        let mut out: Vec<f64> = self
            .tries
            .iter()
            .filter_map(|t| match t {
                Try::Answered { rtt, .. } => Some(rtt.as_secs_f64() * 1000.0),
                Try::TimedOut => None,
            })
            .collect();
        out.sort_by(f64::total_cmp);
        out
    }

    /// The `q` quantile (nearest rank) of the answered round trips, in ms.
    pub fn rtt_ms_quantile(&self, q: f64) -> Option<f64> {
        let rtts = self.rtts_ms();
        let len = rtts.len();
        if len == 0 {
            return None;
        }
        let scaled = (q * len as f64).ceil();
        let rank = if !scaled.is_finite() || scaled <= 1.0 {
            1
        } else {
            let bits = scaled.to_bits();
            let exp = (bits >> 52) & 0x7ff;
            match exp.checked_sub(1023) {
                None => 1,
                Some(shift_exp) if shift_exp >= 63 => len,
                Some(shift_exp) => {
                    let mantissa = (bits & 0x000f_ffff_ffff_ffff_u64) | (1u64 << 52);
                    let val = if shift_exp <= 52 {
                        mantissa >> 52u64.saturating_sub(shift_exp)
                    } else {
                        mantissa << shift_exp.saturating_sub(52)
                    };
                    usize::try_from(val).unwrap_or(len).clamp(1, len)
                }
            }
        };
        rtts.get(rank.saturating_sub(1)).copied()
    }

    /// The reflexive address of the last answered try.
    pub fn reflexive(&self) -> Option<SocketAddr> {
        self.tries.iter().rev().find_map(|t| match t {
            Try::Answered { reflexive, .. } => Some(*reflexive),
            Try::TimedOut => None,
        })
    }

    pub fn json(&self) -> serde_json::Value {
        serde_json::json!({
            "target": self.target.to_string(),
            "tries": self.tries.len(),
            "answered": self.answered(),
            "reflexive": self.reflexive().map(|a| a.to_string()),
            "rtt_ms_p50": self.rtt_ms_quantile(0.5),
            "rtt_ms_p95": self.rtt_ms_quantile(0.95),
        })
    }
}

/// Resolves `target` (`host:port`) and sends `tries` binding requests from one
/// socket, waiting up to `wait` for each answer.
pub async fn check(target: &str, tries: usize, wait: Duration) -> anyhow::Result<Report> {
    let addr = tokio::net::lookup_host(target)
        .await
        .with_context(|| format!("resolve {target}"))?
        .next()
        .ok_or_else(|| anyhow!("resolve {target}: no address"))?;
    let local: SocketAddr = if addr.is_ipv4() { "0.0.0.0:0".parse()? } else { "[::]:0".parse()? };
    let socket = UdpSocket::bind(local).await.context("bind a local UDP socket")?;
    let mut report = Report { target: addr, tries: Vec::with_capacity(tries) };
    let mut buf = vec![0_u8; 1500];
    for _ in 0..tries {
        let mut transaction: TransactionId = [0; 12];
        getrandom::fill(&mut transaction).map_err(|e| anyhow!("random transaction id: {e}"))?;
        let sent = Instant::now();
        socket.send_to(&binding_request(transaction), addr).await.context("send")?;
        let answer = timeout(wait, async {
            loop {
                let (n, from) = socket.recv_from(&mut buf).await?;
                if from != addr {
                    continue;
                }
                // A stale answer to an earlier, timed-out try does not count.
                if let Some(datagram) = buf.get(..n)
                    && let Ok(reflexive) = parse_binding_success(datagram, &transaction)
                {
                    return Ok::<_, std::io::Error>(reflexive);
                }
            }
        })
        .await;
        report.tries.push(match answer {
            Ok(Ok(reflexive)) => Try::Answered { reflexive, rtt: sent.elapsed() },
            Ok(Err(e)) => return Err(e).context("receive"),
            Err(_) => Try::TimedOut,
        });
    }
    Ok(report)
}
