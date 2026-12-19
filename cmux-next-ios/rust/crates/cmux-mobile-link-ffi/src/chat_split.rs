//! The phone's acpmux channel as two connections behind one handle: every chat on the shared
//! one, the chats on screen on a second one on the link's `chat` lane
//! (`cmux_mobile_link::chat_split`, PROTOCOL.md "Lanes"). Swift sends and receives whole
//! messages as on a plain channel and says which chats are on screen.

use std::sync::{Arc, Mutex, PoisonError};

use cmux_mobile_link::chat_split::{Joiner, Router, To};
use cmux_mobile_link::link::{ChannelReceiver, ChannelSender};
use cmux_mobile_link::stream_zstd::StreamReader;
use cmux_mobile_link::{ChannelEvent, Lane};
use tokio::sync::mpsc;

use crate::{ChannelMessage, CmuxMobileError, LinkHandle, on_runtime};

/// Client messages queued per connection before a send waits.
const QUEUE: usize = 256;

enum Inbound {
    Message(Vec<u8>),
    Closed(String, String),
}

/// What the client is told when the chats-on-screen connection ends while the link lives: it
/// attaches its chats again (they are on the shared connection from now on).
const MOVED_BACK: &str =
    r#"{"jsonrpc":"2.0","method":"_acpmux/lagged","params":{"dropped":1,"reason":"chat_lane_closed"}}"#;

struct Shared {
    router: Mutex<Router>,
    /// Per connection, in order: [`To::Shared`], [`To::Own`], [`To::Body`].
    queues: [mpsc::Sender<Vec<u8>>; 3],
    /// One sender at a time computes where its message goes and queues it, so each
    /// connection's order is the order of the sends.
    order: tokio::sync::Mutex<()>,
    own_on_lane: std::sync::atomic::AtomicBool,
    body_on_lane: std::sync::atomic::AtomicBool,
    /// The attempt to open the chats-on-screen connection ended (used or not).
    settled: tokio::sync::watch::Sender<bool>,
}

impl Shared {
    fn router(&self) -> std::sync::MutexGuard<'_, Router> {
        self.router.lock().unwrap_or_else(PoisonError::into_inner)
    }

    async fn queue(&self, out: Vec<(To, Vec<u8>)>) -> bool {
        for (to, bytes) in out {
            let queue = match to {
                To::Shared => self.queues.first(),
                To::Own => self.queues.get(1),
                To::Body => self.queues.get(2),
            };
            let Some(queue) = queue else { return false };
            if queue.send(bytes).await.is_err() && to == To::Shared {
                return false;
            }
        }
        true
    }
}

/// The acpmux channel of a link, split by what is on screen.
#[derive(uniffi::Object)]
pub struct AcpmuxSplitHandle {
    id: u32,
    shared: Arc<Shared>,
    shared_sender: Arc<ChannelSender>,
    inbound: Arc<tokio::sync::Mutex<mpsc::Receiver<Inbound>>>,
    closed: Arc<Mutex<Option<(String, String)>>>,
}

async fn write(sender: Arc<ChannelSender>, mut queue: mpsc::Receiver<Vec<u8>>) {
    while let Some(bytes) = queue.recv().await {
        if sender.send(bytes.into()).await.is_err() {
            return;
        }
    }
}

/// Reads one connection into whole messages, and how it ended. `zstd`: the connection was
/// opened asking for the zstd stream (cmux-mobile-link `stream_zstd.rs`); a Mac that chose it
/// sends whole messages as envelopes, one that did not sends what the joiner reads.
async fn read(mut receiver: ChannelReceiver, inbound: mpsc::Sender<Inbound>, zstd: bool) -> (String, String) {
    let mut joiner = Joiner::default();
    let mut stream = zstd.then(StreamReader::new);
    loop {
        match receiver.recv().await {
            Some(ChannelEvent::Data(bytes)) => {
                let Some(reader) = stream.as_mut() else {
                    if let Some(message) = joiner.push(&bytes) {
                        if inbound.send(Inbound::Message(message)).await.is_err() {
                            return ("closed".into(), String::new());
                        }
                    }
                    continue;
                };
                if let Err(error) = reader.push(&bytes) {
                    tracing::warn!(%error, "an acpmux connection's zstd stream could not be read");
                    return ("protocol".into(), error.to_string());
                }
                // One message decoded at a time, each handed on before the next: a frame of
                // envelopes never expands all at once on the phone.
                loop {
                    let item = match reader.next_message() {
                        Ok(Some(item)) => item,
                        Ok(None) => break,
                        Err(error) => {
                            // Nothing after a bad envelope can be read.
                            tracing::warn!(%error, "an acpmux connection's zstd stream could not be read");
                            return ("protocol".into(), error.to_string());
                        }
                    };
                    let message =
                        if reader.chose_stream() == Some(true) { Some(item) } else { joiner.push(&item) };
                    if let Some(message) = message {
                        if inbound.send(Inbound::Message(message)).await.is_err() {
                            return ("closed".into(), String::new());
                        }
                    }
                }
            }
            Some(ChannelEvent::Closed(info)) => return (info.code, info.reason),
            None => return ("closed".into(), String::new()),
        }
    }
}

#[uniffi::export]
impl LinkHandle {
    /// Open the `acpmux` channel with `args_json` as two connections behind one handle: the
    /// shared one now, and a second for the chats on screen, opened in the background on the
    /// `chat` lane. `second_on_main`: keep the second connection when the link has no `chat`
    /// lane (an older Mac, WebRTC); it is then one more channel on the main stream, which
    /// still takes turns with the shared one frame by frame. Without the second connection
    /// the handle is the shared channel and nothing else.
    pub async fn open_acpmux_split(
        &self,
        args_json: String,
        second_on_main: bool,
    ) -> Result<Arc<AcpmuxSplitHandle>, CmuxMobileError> {
        let args: serde_json::Value = if args_json.trim().is_empty() {
            serde_json::json!({})
        } else {
            serde_json::from_str(&args_json)
                .map_err(|e| CmuxMobileError::InvalidArgument { message: format!("args_json: {e}") })?
        };
        // Each connection is its own channel, with its own stream when it asks for one.
        let zstd = cmux_mobile_link::stream_zstd::asked(&args);
        let link = self.link.clone();
        let opening = link.clone();
        let shared_args = args.clone();
        let channel =
            on_runtime(async move { opening.open_on("acpmux", shared_args, Lane::Bulk).await }).await?;
        let id = channel.id();
        let (shared_sender, shared_receiver) = channel.split();
        let shared_sender = Arc::new(shared_sender);
        let (inbound_tx, inbound_rx) = mpsc::channel(QUEUE);
        let (shared_tx, shared_rx) = mpsc::channel(QUEUE);
        let (own_tx, own_rx) = mpsc::channel(QUEUE);
        let (body_tx, body_rx) = mpsc::channel(QUEUE);
        let shared = Arc::new(Shared {
            router: Mutex::new(Router::new()),
            queues: [shared_tx, own_tx, body_tx],
            order: tokio::sync::Mutex::new(()),
            own_on_lane: std::sync::atomic::AtomicBool::new(false),
            body_on_lane: std::sync::atomic::AtomicBool::new(false),
            settled: tokio::sync::watch::channel(false).0,
        });
        let runtime = crate::runtime();
        runtime.spawn(write(Arc::clone(&shared_sender), shared_rx));
        {
            let inbound = inbound_tx.clone();
            runtime.spawn(async move {
                let (code, reason) = read(shared_receiver, inbound.clone(), zstd).await;
                let _ = inbound.send(Inbound::Closed(code, reason)).await;
            });
        }
        {
            // The connection for large answers, on the `body` lane. No zstd stream on it: its
            // answers (a prompt's image) share little with each other, and a stream holds a
            // 16 MiB window on the phone for the channel's life. It keeps deflate.
            let mut args = args.clone();
            if let Some(args) = args.as_object_mut() {
                args.remove("compressions");
            }
            let (shared, inbound, link) = (Arc::clone(&shared), inbound_tx.clone(), link.clone());
            runtime.spawn(async move {
                let Ok(channel) = link.open_on("acpmux", args, Lane::Body).await else { return };
                let on_lane = channel.sender.on_own_stream();
                let (sender, receiver) = channel.split();
                if !on_lane && !second_on_main {
                    sender.close("eof", "no body lane").await;
                    return;
                }
                shared.body_on_lane.store(on_lane, std::sync::atomic::Ordering::Release);
                tokio::spawn(write(Arc::new(sender), body_rx));
                {
                    let _order = shared.order.lock().await;
                    let out = shared.router().body_opened();
                    shared.queue(out).await;
                }
                let _ = read(receiver, inbound, false).await;
                let _order = shared.order.lock().await;
                shared.router().body_closed();
            });
        }
        {
            let (shared, inbound) = (Arc::clone(&shared), inbound_tx);
            runtime.spawn(async move {
                // Waits (2 s at most) for a lane that is still opening.
                let Ok(channel) = link.open_on("acpmux", args, Lane::Chat).await else {
                    shared.settled.send_replace(true);
                    return;
                };
                let on_lane = channel.sender.on_own_stream();
                let (sender, receiver) = channel.split();
                if !on_lane && !second_on_main {
                    sender.close("eof", "no chat lane").await;
                    shared.settled.send_replace(true);
                    return;
                }
                shared.own_on_lane.store(on_lane, std::sync::atomic::Ordering::Release);
                let sender = Arc::new(sender);
                tokio::spawn(write(Arc::clone(&sender), own_rx));
                {
                    let _order = shared.order.lock().await;
                    let out = shared.router().own_opened();
                    shared.queue(out).await;
                }
                shared.settled.send_replace(true);
                let (code, reason) = read(receiver, inbound.clone(), zstd).await;
                if code == "protocol" {
                    sender.close(&code, &reason).await;
                }
                // The second connection ended and the link (the shared one) did not.
                {
                    let _order = shared.order.lock().await;
                    shared.router().own_closed();
                }
                let _ = inbound.send(Inbound::Message(MOVED_BACK.as_bytes().to_vec())).await;
            });
        }
        Ok(Arc::new(AcpmuxSplitHandle {
            id,
            shared,
            shared_sender,
            inbound: Arc::new(tokio::sync::Mutex::new(inbound_rx)),
            closed: Arc::new(Mutex::new(None)),
        }))
    }
}

#[uniffi::export]
impl AcpmuxSplitHandle {
    pub fn id(&self) -> u32 {
        self.id
    }

    /// One whole client message.
    pub async fn send(&self, data: Vec<u8>) -> Result<(), CmuxMobileError> {
        let shared = Arc::clone(&self.shared);
        let sent = on_runtime(async move {
            let _order = shared.order.lock().await;
            let out = shared.router().client(&data);
            shared.queue(out).await
        })
        .await;
        if sent {
            Ok(())
        } else {
            Err(cmux_mobile_link::LinkError::Closed("acpmux channel closed".into()).into())
        }
    }

    /// The acpmux session ids of the chats on screen now (empty: none), for a caller that
    /// sends no `_cmux/open_chats` (the split reads that hint by itself). A chat that came on
    /// or left must be attached again by the caller, from the last record it applied: that
    /// attach is what moves it (`cmux_mobile_link::chat_split`, "Handover").
    pub async fn set_on_screen(&self, sessions: Vec<String>) {
        let shared = Arc::clone(&self.shared);
        on_runtime(async move {
            let _order = shared.order.lock().await;
            let out = shared.router().set_active(sessions);
            shared.queue(out).await;
        })
        .await;
    }

    /// Waits until the chats-on-screen connection is open (or will not be), then names the
    /// chats that are on the wrong connection (each once): open but attached on the shared
    /// one, or closed and detached from the other. The caller attaches each again from its
    /// last record, which moves it. Call it after each `_cmux/open_chats` it sent. Empty when
    /// nothing moved, or without that connection.
    pub async fn chats_to_move(&self) -> Vec<String> {
        let shared = Arc::clone(&self.shared);
        on_runtime(async move {
            let mut settled = shared.settled.subscribe();
            if settled.wait_for(|done| *done).await.is_err() {
                return Vec::new();
            }
            let _order = shared.order.lock().await;
            shared.router().take_stranded()
        })
        .await
    }

    /// Whether the chats on screen have a connection of their own now.
    pub fn has_second_connection(&self) -> bool {
        self.shared.router().has_own()
    }

    /// Whether that connection rides the `chat` lane's own stream.
    pub fn second_on_chat_lane(&self) -> bool {
        self.shared.own_on_lane.load(std::sync::atomic::Ordering::Acquire)
    }

    /// Whether large answers (a prompt's image) have a connection of their own now, and
    /// whether it rides the `body` lane's own stream.
    pub fn has_body_connection(&self) -> bool {
        self.shared.router().has_body()
    }

    pub fn body_on_body_lane(&self) -> bool {
        self.shared.body_on_lane.load(std::sync::atomic::Ordering::Acquire)
    }

    /// The next whole message of any of the connections. Calls are serialized; after `Closed`
    /// every call returns the same `Closed`.
    pub async fn recv(&self) -> ChannelMessage {
        if let Some((code, reason)) = self.closed.lock().unwrap_or_else(PoisonError::into_inner).clone() {
            return ChannelMessage::Closed { code, reason };
        }
        let inbound = Arc::clone(&self.inbound);
        let closed = Arc::clone(&self.closed);
        on_runtime(async move {
            let (code, reason) = match inbound.lock().await.recv().await {
                Some(Inbound::Message(bytes)) => return ChannelMessage::Data { bytes },
                Some(Inbound::Closed(code, reason)) => (code, reason),
                None => ("closed".into(), String::new()),
            };
            *closed.lock().unwrap_or_else(PoisonError::into_inner) = Some((code.clone(), reason.clone()));
            ChannelMessage::Closed { code, reason }
        })
        .await
    }

    pub async fn close(&self, code: String, reason: String) {
        let sender = Arc::clone(&self.shared_sender);
        on_runtime(async move { sender.close(&code, &reason).await }).await;
    }
}
