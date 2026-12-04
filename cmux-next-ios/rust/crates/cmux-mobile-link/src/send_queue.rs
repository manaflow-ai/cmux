//! What the signaling socket sends next: JSON text (offers, answers, ICE,
//! `wg-*`, `bye`) and WebSocket pings, in order. WireGuard datagrams never
//! ride this socket (PROTOCOL.md: the backend relay frames are retired; a
//! tunnel without a UDP path uses TURN over TLS).

use std::collections::VecDeque;
use std::sync::{Mutex, PoisonError};

use futures_util::{Sink, SinkExt};
use tokio::sync::Notify;
use tokio_tungstenite::tungstenite::Message;

use crate::signaling::SignalingError;

/// What the writer sends.
#[derive(Debug, PartialEq, Eq)]
pub(crate) enum Signal {
    Text(String),
    Ping,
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
#[derive(Default)]
pub(crate) struct SendQueue {
    queues: Mutex<Queues>,
    ready: Notify,
    /// The writer finished: every queued signal went out (or the socket failed).
    done: Notify,
}

impl SendQueue {
    fn lock(&self) -> std::sync::MutexGuard<'_, Queues> {
        self.queues.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub(crate) fn push_signal(&self, signal: Signal) -> Result<(), SignalingError> {
        {
            let mut queues = self.lock();
            if queues.closed || queues.closing {
                return Err(SignalingError::Closed);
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
            }));
        }
        queues.closing.then_some(None)
    }

    fn finish(&self) {
        {
            let mut queues = self.lock();
            queues.closed = true;
            queues.signals.clear();
        }
        self.done.notify_waiters();
    }

    /// Waits until the writer is gone: after a [`Self::close`], everything queued before it went out.
    pub(crate) async fn finished(&self) {
        loop {
            let done = self.done.notified();
            if self.lock().closed {
                return;
            }
            done.await;
        }
    }

    /// Send what is queued on `sink`, in order, until a close or a send
    /// fails; then close the sink.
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
            if sink.send(message).await.is_err() {
                break;
            }
        }
        self.finish();
        let _ = sink.close().await;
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

    /// `finished` resolves only once the writer sent what was queued before the close (a sign-off
    /// waits on it before hostd stops).
    #[tokio::test]
    async fn finished_waits_until_the_queued_signals_went_out() {
        let queue = Arc::new(SendQueue::default());
        let (sent_tx, mut sent) = tokio::sync::mpsc::unbounded_channel::<Message>();
        queue.push_signal(Signal::Text("signed_out".into())).unwrap();
        queue.close();
        let waiter = tokio::spawn({
            let queue = Arc::clone(&queue);
            async move { queue.finished().await }
        });
        tokio::task::yield_now().await;
        assert!(!waiter.is_finished(), "nothing went out yet");
        let sink = Box::pin(futures_util::sink::unfold(sent_tx, |sent, message: Message| async move {
            sent.send(message).map_err(|_| ())?;
            Ok::<_, ()>(sent)
        }));
        let writer = tokio::spawn({
            let queue = Arc::clone(&queue);
            async move { queue.write_out(sink).await }
        });
        tokio::time::timeout(Duration::from_secs(5), waiter).await.unwrap().unwrap();
        assert_eq!(sent.try_recv().unwrap(), Message::Text("signed_out".into()));
        writer.await.unwrap();
        // A wait that starts after the writer is gone returns at once.
        tokio::time::timeout(Duration::from_secs(1), queue.finished()).await.unwrap();
    }
}
