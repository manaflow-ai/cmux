//! Loss on the way in that ultra's class repair rules read, and the reports
//! of it the two sides trade in their hellos (RFD 0164 B6): the sender of
//! media sees only the other direction's loss, so the receiver tells it.

use crate::ultra_auto::LossSample;

/// Datagrams the loss window spans before it halves.
const LOSS_WINDOW: u64 = 2000;
/// Datagrams lost in the window before this side reports itself lossy to
/// the peer: one loss is not a lossy link.
const LOSSY_MIN_LOST: u64 = 2;

/// Benches only: `ON,OFF` in basis points (hundredths of a percent) sets the
/// line where the lossy report turns on (above ON) and off (at or below
/// OFF), so lines can be measured against each other (RFD 0164 B6). Anything
/// else, or unset, keeps [`LossyLine::MEDIA`].
pub const LOSSY_LINE_ENV: &str = "CMUX_WG_ULTRA_LOSSY_LINE";

/// Where the lossy report turns on and off, in basis points of the window.
/// The report is read only by media's class rule (the peer's media goes the
/// way this side measures), so its line is media's, not the 1 % that screen
/// state reads from its own window.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct LossyLine {
    pub(crate) on_bp: u64,
    pub(crate) off_bp: u64,
}

impl LossyLine {
    /// The line #66405 shipped: on above 1 %, off at or below 0.5 %. At 1 %
    /// link loss it sits on the link's rate, so repair ran part of the time
    /// and 20 of 596 frames were lost (always-on: 1). Kept for the tests.
    #[cfg(test)]
    pub(crate) const ONE_PERCENT: Self = Self { on_bp: 100, off_bp: 50 };
    /// Media's line (RFD 0164 B6 second pass; numbers in the PR).
    pub(crate) const MEDIA: Self = Self { on_bp: 25, off_bp: 5 };

    pub(crate) fn from_setting(value: Option<&str>) -> Self {
        let parsed = value.and_then(|value| {
            let (on, off) = value.trim().split_once(',')?;
            let on: u64 = on.trim().parse().ok()?;
            let off: u64 = off.trim().parse().ok()?;
            (on > 0 && off < on && on <= 10_000).then_some(Self { on_bp: on, off_bp: off })
        });
        parsed.unwrap_or(Self::MEDIA)
    }

    fn setting() -> Self {
        static LINE: std::sync::OnceLock<LossyLine> = std::sync::OnceLock::new();
        *LINE.get_or_init(|| Self::from_setting(std::env::var(LOSSY_LINE_ENV).ok().as_deref()))
    }

    /// Whether the report turns on: at least [`LOSSY_MIN_LOST`] lost (one
    /// loss is noise at any rate), and the window above the line. A count
    /// of losses, not of datagrams, so 5 % loss turns it on after about 40
    /// datagrams, not after a fixed few hundred: media sent before then goes
    /// unrepaired.
    fn above_on(self, lost: u64, total: u64) -> bool {
        lost >= LOSSY_MIN_LOST && lost.saturating_mul(10_000) > self.on_bp.saturating_mul(total)
    }

    fn above_off(self, lost: u64, total: u64) -> bool {
        lost.saturating_mul(10_000) > self.off_bp.saturating_mul(total)
    }
}

/// Loss on the way in over a recent window of datagrams: `lost` of `total`,
/// both halved when `total` passes [`LOSS_WINDOW`].
#[derive(Debug, Default, Clone, Copy)]
pub(crate) struct LossWindow {
    lost: u64,
    total: u64,
}

impl LossWindow {
    pub(crate) fn add(&mut self, sample: LossSample) {
        self.lost = self.lost.saturating_add(sample.lost);
        self.total = self.total.saturating_add(sample.received).saturating_add(sample.lost);
        if self.total > LOSS_WINDOW {
            self.lost /= 2;
            self.total /= 2;
        }
    }

    /// Measured loss is above 1 %.
    pub(crate) fn above_one_percent(&self) -> bool {
        self.lost.saturating_mul(100) > self.total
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

    /// Whether to tell the peer this side loses media on the way in
    /// (counting what parity rebuilt as lost, so the repair the report turns
    /// on does not turn it off again), on media's line ([`LossyLine::MEDIA`],
    /// or [`LOSSY_LINE_ENV`] on a bench). It turns on above the line's `on`
    /// and off at or below its `off`, so loss near the line does not send a
    /// hello every pass.
    pub(crate) fn report(&mut self) -> bool {
        self.report_on(LossyLine::setting())
    }

    pub(crate) fn report_on(&mut self, line: LossyLine) -> bool {
        let LossWindow { lost, total } = self.window;
        self.reported =
            if self.reported { line.above_off(lost, total) } else { line.above_on(lost, total) };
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

    #[test]
    fn the_lossy_line_setting_reads_valid_pairs_only() {
        assert_eq!(LossyLine::from_setting(None), LossyLine::MEDIA);
        assert_eq!(LossyLine::from_setting(Some(" 100, 50 ")), LossyLine::ONE_PERCENT);
        for bad in ["", "25", "0,0", "50,50", "10,20", "x,1", "20000,1"] {
            assert_eq!(LossyLine::from_setting(Some(bad)), LossyLine::MEDIA, "{bad:?}");
        }
    }

    fn feed(loss: &mut InboundLoss, line: LossyLine, lost: u64, received: u64) -> bool {
        loss.add(LossSample { lost, received, ..LossSample::default() });
        loss.report_on(line)
    }

    /// Media's line turns on at a loss the 1 % line never reports, needs two
    /// losses to do it, and stays on until the window is nearly clean.
    #[test]
    fn medias_line_reports_loss_below_one_percent() {
        let line = LossyLine::MEDIA;
        let mut loss = InboundLoss::default();
        assert!(!feed(&mut loss, line, 1, 9), "one loss is not enough");
        assert!(!feed(&mut loss, line, 1, 989), "2 of 1000 is 0.2 %");
        assert!(feed(&mut loss, line, 1, 0), "3 of 1001 is above 0.25 %");
        assert!(feed(&mut loss, line, 0, 799), "3 of 1800 (0.17 %) stays on");
        for _ in 0..8 {
            feed(&mut loss, line, 0, 1000);
        }
        assert!(!loss.report_on(line), "a clean window turns it off");

        let mut old = InboundLoss::default();
        assert!(!feed(&mut old, LossyLine::ONE_PERCENT, 5, 995), "0.5 % is under 1 %");
    }
}
