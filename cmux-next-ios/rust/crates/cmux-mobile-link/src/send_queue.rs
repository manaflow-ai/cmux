//! What the signaling socket sends next: JSON text (offers, answers, ICE,
//! `wg-*`, `bye`) and WebSocket pings, in order. WireGuard datagrams never
//! ride this socket (PROTOCOL.md: the backend relay frames are retired; a
//! tunnel without a UDP path uses TURN over TLS).

use std::collections::VecDeque;
use std::sync::{Mutex, PoisonError};
use std::time::Duration;

use futures_util::{Sink, SinkExt};
use tokio::sync::{Notify, watch};
use tokio_tungstenite::tungstenite::Message;

use crate::signaling::SignalingError;

/// Maximum queued signaling messages before the queue rejects new sends.
const MAX_SIGNAL_QUEUE: usize = 256;
/// Bound on a single WebSocket write before treating the signaling stream as stalled.
const WRITE_TIMEOUT: Duration = Duration::from_secs(10);
/// Bound on the closing handshake once the writer stops.
const CLOSE_TIMEOUT: Duration = Duration::from_secs(2);

/// What the writer sends.
#[derive(Debug, PartialEq, Eq)]
pub(crate) enum Signal {
    Text(String),
    Ping,
    /// Liveness probe ping carrying a unique nonce echoed in the peer's Pong frame.
    ProbePing(u64),
}

#[derive(Default)]
struct Queues {
    signals: VecDeque<Signal>,
    /// Close requested: what is queued already still goes out.
    closing: bool,
    /// The writer is gone: nothing is accepted any more.
    closed: bool,
}

/// The outgoing side of one signaling socket.
pub(crate) struct SendQueue {
    queues: Mutex<Queues>,
    ready: Notify,
    dead: watch::Sender<bool>,
}

impl Default for SendQueue {
    fn default() -> Self {
        Self { queues: Mutex::new(Queues::default()), ready: Notify::new(), dead: watch::channel(false).0 }
    }
}

impl SendQueue {
    fn lock(&self) -> std::sync::MutexGuard<'_, Queues> {
        self.queues.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub(crate) fn dead(&self) -> watch::Receiver<bool> {
        self.dead.subscribe()
    }

    pub(crate) fn push_signal(&self, signal: Signal) -> Result<(), SignalingError> {
        {
            let mut queues = self.lock();
            if queues.closed || queues.closing {
                return Err(SignalingError::Closed);
            }
            if queues.signals.len() >= MAX_SIGNAL_QUEUE {
                // Shed stale keepalive pings first; if full of real signals, fail closed.
                if let Some(pos) = queues.signals.iter().position(|item| *item == Signal::Ping) {
                    queues.signals.remove(pos);
                } else {
                    return Err(SignalingError::Closed);
                }
            }
            queues.signals.push_back(signal);
        }
        self.ready.notify_one();
        Ok(())
    }

    /// Ask the writer to close the socket once the signals already queued
    /// are sent.
    pub(crate) fn close(&self) {
        self.lock().closing = true;
        self.ready.notify_one();
    }

    /// The next message; `Some(None)` once closing and the queue is empty.
    fn pop(&self) -> Option<Option<Message>> {
        let mut queues = self.lock();
        if let Some(signal) = queues.signals.pop_front() {
            return Some(Some(match signal {
                Signal::Text(text) => Message::Text(text.into()),
                Signal::Ping => Message::Ping(Vec::new().into()),
                Signal::ProbePing(nonce) => Message::Ping(nonce.to_be_bytes().to_vec().into()),
            }));
        }
        queues.closing.then_some(None)
    }

    fn finish(&self) {
        let mut queues = self.lock();
        queues.closed = true;
        queues.signals.clear();
        drop(queues);
        let _ = self.dead.send_replace(true);
    }

    /// Send what is queued on `sink`, in order, until a close or a send
    /// fails or stalls past [`WRITE_TIMEOUT`]; then close the sink.
    pub(crate) async fn write_out<S>(&self, mut sink: S)
    where
        S: Sink<Message> + Unpin,
    {
        loop {
            let message = loop {
                let ready = self.ready.notified();
                if let Some(message) = self.pop() {
                    break message;
                }
                ready.await;
            };
            let Some(message) = message else { break };
            if !matches!(tokio::time::timeout(WRITE_TIMEOUT, sink.send(message)).await, Ok(Ok(()))) {
                break;
            }
        }
        self.finish();
        let _ = tokio::time::timeout(CLOSE_TIMEOUT, sink.close()).await;
    }
}

#[cfg(test)]
mod tests {
    use std::sync::Arc;
    use std::time::Duration;

    use super::*;

    #[tokio::test]
    async fn signals_go_out_in_order_then_the_queue_closes() {
        let queue = Arc::new(SendQueue::default());
        let (sent_tx, mut sent) = tokio::sync::mpsc::unbounded_channel::<Message>();
        let sink = Box::pin(futures_util::sink::unfold(sent_tx, |sent, message: Message| async move {
            sent.send(message).map_err(|_| ())?;
            Ok::<_, ()>(sent)
        }));
        queue.push_signal(Signal::Text("offer".into())).unwrap();
        queue.push_signal(Signal::Ping).unwrap();
        queue.push_signal(Signal::Text("bye".into())).unwrap();
        queue.close();
        tokio::time::timeout(Duration::from_secs(5), queue.write_out(sink)).await.unwrap();
        let mut order = Vec::new();
        while let Ok(message) = sent.try_recv() {
            order.push(message);
        }
        assert_eq!(
            order,
            vec![
                Message::Text("offer".into()),
                Message::Ping(Vec::new().into()),
                Message::Text("bye".into())
            ]
        );
        assert!(queue.push_signal(Signal::Ping).is_err());
    }
}
