//! Loss on the way in that ultra's class repair rules read, and the reports
//! of it the two sides trade in their hellos (RFD 0164 B6): the sender of
//! media sees only the other direction's loss, so the receiver tells it.

use crate::ultra_auto::LossSample;

/// Datagrams the loss window spans before it halves.
const LOSS_WINDOW: u64 = 2000;
/// Datagrams the window must hold before this side reports itself lossy to
/// the peer: one lost of a handful is not 1 %.
const LOSSY_MIN_DATAGRAMS: u64 = 100;

/// Loss on the way in over a recent window of datagrams: `lost` of `total`,
/// both halved when `total` passes [`LOSS_WINDOW`].
#[derive(Debug, Default, Clone, Copy)]
pub(crate) struct LossWindow {
    lost: u64,
    total: u64,
}

impl LossWindow {
    pub(crate) fn add(&mut self, sample: LossSample) {
        self.lost += sample.lost;
        self.total += sample.received + sample.lost;
        if self.total > LOSS_WINDOW {
            self.lost /= 2;
            self.total /= 2;
        }
    }

    /// Measured loss is above 1 %.
    pub(crate) fn above_one_percent(&self) -> bool {
        self.lost * 100 > self.total
    }
}

/// This side's [`LossWindow`] with the report it sent the peer and the one
/// the peer sent back.
#[derive(Debug, Default, Clone, Copy)]
pub(crate) struct InboundLoss {
    window: LossWindow,
    /// This side told the peer it loses more than 1 % on the way in.
    reported: bool,
    /// The peer's hello says it loses more than 1 % on the way in: loss in
    /// the direction this side's media goes, which `window` cannot see.
    peer: bool,
}

impl InboundLoss {
    pub(crate) fn add(&mut self, sample: LossSample) {
        self.window.add(sample);
    }

    /// Whether a class rule reads loss: this side's window above 1 %, or for
    /// media, which goes the other way, the peer's report.
    pub(crate) fn lossy_for(&self, media: bool) -> bool {
        self.window.above_one_percent() || (media && self.peer)
    }

    /// Whether to tell the peer this side loses more than 1 % on the way in
    /// (counting what parity rebuilt as lost, so the repair the report turns
    /// on does not turn it off again). It turns on above 1 % over at least
    /// [`LOSSY_MIN_DATAGRAMS`] and off at or below 0.5 %, so loss near the
    /// line does not send a hello every pass.
    pub(crate) fn report(&mut self) -> bool {
        let LossWindow { lost, total } = self.window;
        self.reported = if self.reported {
            lost * 200 > total
        } else {
            total >= LOSSY_MIN_DATAGRAMS && self.window.above_one_percent()
        };
        self.reported
    }

    pub(crate) fn set_peer(&mut self, lossy: bool) {
        self.peer = lossy;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_loss_window_forgets_old_loss() {
        let mut window = LossWindow::default();
        window.add(LossSample { lost: 100, received: 900, ..LossSample::default() });
        assert!(window.above_one_percent());
        for _ in 0..20 {
            window.add(LossSample { received: 1000, ..LossSample::default() });
        }
        assert!(!window.above_one_percent());
    }
}
