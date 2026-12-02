//! The holder's side of wire version 6 (`crate::suspend`, RFD 0202).

use super::{Holder, error_code};
use crate::suspend;
use crate::wire::Kind;

impl Holder {
    /// Wire version 6 (`crate::suspend`): the guest is about to be
    /// snapshotted. Every frame before the notice is handled, and the rings
    /// are memory the snapshot keeps, so answering is all a quiesce takes.
    pub(super) fn suspend_notice(&mut self, payload: &[u8]) -> Result<(), (u16, String)> {
        let notice = suspend::SuspendNotice::decode(payload)
            .map_err(|error| (error_code::BAD_PAYLOAD, error.to_string()))?;
        self.queue(Kind::SuspendNotice, 0, &suspend::encode_quiesced(notice.nonce), Vec::new());
        Ok(())
    }

    /// Wire version 6: the guest runs again after a restore. The token file
    /// is reread at once: the restore may be on another host, whose daemon
    /// adopts by the token it holds there.
    pub(super) fn resumed(&mut self, payload: &[u8]) -> Result<(), (u16, String)> {
        suspend::Resumed::decode(payload)
            .map_err(|error| (error_code::BAD_PAYLOAD, error.to_string()))?;
        self.token_checked = None;
        Ok(())
    }
}
