//! Per-chat channel and bounded observation of startup options.

use super::*;

/// A chat's inbound channel ([`Session::inbound`]).
pub(in crate::hub) struct InboundChannel {
    pub(in crate::hub) start_model:
        std::sync::OnceLock<std::sync::Weak<crate::hub::tap::start_options::StartModel>>,
    pub(in crate::hub) tx: mpsc::Sender<Inbound>,
    pub(in crate::hub) rx: Mutex<Option<mpsc::Receiver<Inbound>>>,
}

/// How many items a chat's inbound channel holds before its producers wait.
const INBOUND_CAPACITY: usize = 1024;

impl Session {
    /// The chat's inbound channel, made now when this is its first use.
    pub(in crate::hub) fn inbound_channel(&self) -> &InboundChannel {
        self.inbound.get_or_init(|| {
            let (tx, rx) = mpsc::channel(INBOUND_CAPACITY);
            InboundChannel { start_model: Default::default(), tx, rx: Mutex::new(Some(rx)) }
        })
    }

    /// The chat's own sender ([`Session::inbound_channel`]).
    pub(in crate::hub) fn inbound_tx(&self) -> &mpsc::Sender<Inbound> {
        &self.inbound_channel().tx
    }

    /// The receiver, while no inbound loop holds it ([`Session::inbound_channel`]).
    pub(in crate::hub) fn inbound_rx(&self) -> &Mutex<Option<mpsc::Receiver<Inbound>>> {
        &self.inbound_channel().rx
    }
}
