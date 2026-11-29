//! The desktop follows the viewer's pane while the session runs (cap `view.resize`), the way a
//! Remote Desktop session follows its client window: the viewer sends `view_size` as its pane
//! changes size, and once the person has stopped dragging ([`SETTLE_US`] after the last one) a host
//! that owns its desktop (a Linux host's own virtual display, `x11_fit`) sets it to the pane's
//! size in points, opens its capture and encoder again at that size, answers `resized` and sends
//! a keyframe of the new picture. The session, its link and its frame numbers go on; no
//! reconnect (Leo, 2026-11-29: "ok well the hetzner thing was quite uncomfy the clipboard was
//! not shared to the screen sharing thing etc").
//!
//! Any other host (a person's real desktop, a Mac, the Wayland portal, one shared window) never
//! offers the cap and ignores the message.

use super::{MediaSession, SessionCfg};
use crate::carrier::Carrier;
use cmux_rd_proto::rd_doc::ViewSize;

/// How long the pane's size must hold before the desktop follows it: a drag sends a size every
/// frame, and each resize opens the capture and encoder again, so only the size the person
/// stops at is applied.
pub const SETTLE_US: u64 = 300_000;

/// How a session opens its desktop again at a new size.
pub(super) struct LiveResize {
    #[cfg_attr(not(all(feature = "link", target_os = "linux")), allow(dead_code))]
    cfg: SessionCfg,
    #[cfg_attr(not(all(feature = "link", target_os = "linux")), allow(dead_code))]
    cursor: bool,
    /// The newest pane size the viewer sent, not applied yet, and when it is due: [`SETTLE_US`]
    /// after it arrived, then once the encode thread has finished its frame.
    pending: Option<(ViewSize, u64)>,
}

impl LiveResize {
    /// The session's live resize, when this host may resize the desktop it streams and the
    /// viewer negotiated `view.resize`.
    pub(super) fn for_session(cfg: &SessionCfg, negotiated_caps: &[String]) -> Option<Self> {
        let asked = negotiated_caps.iter().any(|c| c == cmux_rd_core::service::caps::VIEW_RESIZE);
        (asked && offers_view_resize(cfg)).then(|| Self {
            cfg: cfg.clone(),
            cursor: super::wants_cursor(negotiated_caps),
            pending: None,
        })
    }

    /// When the pending size is due, for the session loop's wait.
    pub(super) fn next_deadline_us(&self) -> Option<u64> {
        self.pending.map(|(_, due)| due)
    }
}

/// Whether this host can resize the desktop a session of `cfg` streams: X11 capture of the whole
/// screen of the host's own virtual display (`CMUX_VIRTUAL_DISPLAY`).
pub fn offers_view_resize(cfg: &SessionCfg) -> bool {
    #[cfg(all(feature = "link", target_os = "linux"))]
    {
        let own = std::env::var(crate::linux_host::VIRTUAL_DISPLAY_ENV).ok();
        cfg.window.is_none()
            && cfg.capture == crate::capture_backend::CaptureBackend::X11
            && crate::x11_fit::is_own_virtual_display(&cfg.display, own.as_deref())
    }
    #[cfg(not(all(feature = "link", target_os = "linux")))]
    {
        let _ = cfg;
        false
    }
}

impl MediaSession {
    /// The viewer's pane is now `view` (at `now_us`): applied once it has held [`SETTLE_US`]
    /// and the encode thread is idle. Ignored by a session that cannot resize its desktop.
    pub(super) fn on_view_size(&mut self, view: ViewSize, now_us: u64) {
        if let Some(resize) = self.resize.as_mut() {
            resize.pending = Some((view, now_us + SETTLE_US));
        }
    }

    /// Applies the newest pane size the viewer sent, once no frame is encoding: the desktop to
    /// the pane's size, capture and encoder opened again at it, `resized` to the viewer and a
    /// keyframe of the new picture. `Err` only when the session can no longer stream.
    pub(super) fn apply_view_size(
        &mut self,
        carrier: &mut dyn Carrier,
        now_us: u64,
    ) -> Result<(), String> {
        let Some(resize) = self.resize.as_mut() else { return Ok(()) };
        let Some((view, due)) = resize.pending else { return Ok(()) };
        if now_us < due || !self.encoder.is_idle() {
            return Ok(());
        }
        resize.pending = None;
        #[cfg(all(feature = "link", target_os = "linux"))]
        {
            self.resize_to(view, carrier)
        }
        #[cfg(not(all(feature = "link", target_os = "linux")))]
        {
            let _ = (view, carrier);
            Ok(())
        }
    }

    #[cfg(all(feature = "link", target_os = "linux"))]
    fn resize_to(&mut self, view: ViewSize, carrier: &mut dyn Carrier) -> Result<(), String> {
        use crate::wire::Control;
        let Some((cfg, cursor)) = self.resize.as_ref().map(|r| (r.cfg.clone(), r.cursor)) else {
            return Ok(());
        };
        let target = crate::x11_fit::target(view, crate::x11_fit::MAX);
        let before = self.desktop.size();
        if target == before {
            return Ok(());
        }
        let started = std::time::Instant::now();
        let display = cfg.display.clone();
        if let Err(e) = crate::x11_fit::set_size(&display, target) {
            // The desktop kept its size: the session streams it as it is.
            eprintln!("rd-host: the virtual display {display} kept its size: {e}");
            return Ok(());
        }
        // Keys and buttons the viewer holds go up on the desktop that had them.
        self.release_input();
        let opened = super::OpenedDesktop::open(&cfg, cursor)
            .map_err(|e| format!("capture at the new size: {e}"))?;
        let super::OpenedDesktop { mut desktop, frames, .. } = opened;
        // SECURITY: the first frame at the new size leaves out the windows the app asked for.
        desktop.ready_for_start().map_err(|e| format!("capture at the new size: {e}"))?;
        // The old encode thread is idle: it ends at once and closes the old capture.
        self.encoder = crate::encode_thread::EncodeThread::spawn(frames)
            .map_err(|e| format!("encoder at the new size: {e}"))?;
        self.desktop = desktop;
        self.held_damage = None;
        let (width, height) = self.desktop.size();
        carrier
            .send_control(&Control::Resized { width, height })
            .map_err(|e| format!("control write failed: {e}"))?;
        if let Some(req) = self.engine.resize_main(width, height, super::now_us()) {
            self.encoder.submit(req);
        }
        eprintln!(
            "rd-host: the virtual display {display} follows the viewer's pane: {}x{} -> {width}x{height} ({} ms)",
            before.0,
            before.1,
            started.elapsed().as_millis()
        );
        Ok(())
    }
}
