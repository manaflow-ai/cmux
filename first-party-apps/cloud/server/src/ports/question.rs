//! Asking a machine whether it carries a forwarded port, off the serve loop. The machine may never
//! answer (a hung link), and the loop serves every other op of the Cloud page meanwhile: so
//! `cloud.port.forward` answers [`PORT_WAIT`], crate::link::park starts the question on a worker,
//! and the op runs again with the answer, or with [`TunnelError::Silent`] after [`LIMIT`].

use super::{PortTunnel, TunnelError};
use crate::link::{Carrier, LinkWake};
use std::sync::{Arc, Mutex, PoisonError};
use std::time::Duration;

/// The internal answer of an op that waits for its machine's. It never reaches the host.
pub(crate) const PORT_WAIT: &str = "cmux.cloud.internal.port_wait";

/// Bound on the whole question, the connect to the link included.
pub(crate) const LIMIT: Duration = Duration::from_secs(10);

pub(crate) struct Question {
    pub(crate) tunnel: Arc<dyn PortTunnel>,
    pub(crate) carrier: Carrier,
    pub(crate) port: u16,
}

/// Why the machine does not reach the port (`None`: it does), on link `generation`.
#[derive(Clone)]
pub(crate) struct Answer {
    pub(crate) generation: u64,
    pub(crate) trouble: Option<TunnelError>,
}

/// Where the worker leaves its answer. Dropping it (a cancelled op) drops the answer too.
#[derive(Clone)]
pub(crate) struct Reply {
    generation: u64,
    said: Arc<Mutex<Option<Answer>>>,
}

impl Reply {
    /// The answer once it is there; `Silent` when `late` and there is none.
    pub(crate) fn take(&self, late: bool) -> Option<Answer> {
        let said = self.said.lock().unwrap_or_else(PoisonError::into_inner).take();
        said.or_else(|| {
            late.then_some(Answer {
                generation: self.generation,
                trouble: Some(TunnelError::Silent),
            })
        })
    }
}

impl Question {
    /// Asks here and now.
    pub(crate) fn ask(&self) -> Answer {
        let trouble = self.tunnel.try_open(&self.carrier, "localhost", self.port).err();
        Answer { generation: self.carrier.generation, trouble }
    }

    /// Asks on a worker, which wakes the loop when it is done.
    pub(crate) fn ask_on_worker(self, wake: Option<LinkWake>) -> std::io::Result<Reply> {
        let reply = Reply { generation: self.carrier.generation, said: Arc::default() };
        let said = Arc::clone(&reply.said);
        std::thread::Builder::new().name("cmux-cloud-port-ask".into()).spawn(move || {
            let answer = self.ask();
            *said.lock().unwrap_or_else(PoisonError::into_inner) = Some(answer);
            if let Some(wake) = wake {
                wake();
            }
        })?;
        Ok(reply)
    }
}
