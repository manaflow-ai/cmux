//! A Linux host's own virtual display sized to the viewer's pane, the way a Remote Desktop
//! session sizes its desktop to the client window: no letterbox bars around a picture scaled
//! into a pane of another shape (Leo, 2026-11-29: "ok well the hetzner thing was quite uncomfy
//! the clipboard was not shared to the screen sharing thing etc").
//!
//! Only the virtual display cmux owns (`cmux-screen-display.service`, named by
//! `CMUX_VIRTUAL_DISPLAY` in the host unit) is ever resized; a person's real X desktop keeps its
//! size and the picture is fitted as before. That display's Xvfb runs with a framebuffer of
//! [`MAX`] (`linux_host::setup::display_unit`), its largest size; it starts at [`DEFAULT`], and a
//! session whose viewer sent its pane size (`a=cmux-rd-view-size`) sets a RandR mode of the pane's
//! size in points for the session, then puts [`DEFAULT`] back when the session ends, so an
//! agent's apps on that display find the size they had.
//!
//! The pane's size in points, not in pixels: X apps on Xvfb draw at 96 dpi, so a desktop of the
//! pane's Retina pixels would draw every app at half size until each one is restarted at a higher
//! dpi. Points keep the apps' size as before, fill the pane edge to edge, and encode a quarter of
//! the pixels.

use cmux_rd_proto::rd_doc::ViewSize;

/// The largest desktop the virtual display can take: the Xvfb framebuffer (`-screen 0 MAX`).
/// 5K, a full-screen pane on a 5K display at 1x; about 59 MB of framebuffer.
pub const MAX: (u32, u32) = (5120, 2880);
/// The desktop between sessions, and the one a viewer without a pane size gets: the size the
/// virtual display had before it could be resized.
pub const DEFAULT: (u32, u32) = (1920, 1080);
/// The smallest desktop a pane asks for: below it a window manager's and a browser's own
/// chrome no longer fit, so a smaller pane gets this and fits it (with bars) instead.
pub const MIN: (u32, u32) = (800, 500);

/// The desktop size for a pane of `view`: its size in points (pixels over the scale), even, at
/// least [`MIN`] and at most `max` on each side, keeping the pane's shape when it has to shrink.
pub fn target(view: ViewSize, max: (u32, u32)) -> (u32, u32) {
    let scale = view.scale.max(1);
    let (mut w, mut h) = (view.width / scale, view.height / scale);
    if w == 0 || h == 0 {
        return DEFAULT;
    }
    // Too large for the framebuffer: shrink both sides by the same factor.
    if w > max.0 || h > max.1 {
        let by_w = f64::from(max.0) / f64::from(w);
        let by_h = f64::from(max.1) / f64::from(h);
        let k = by_w.min(by_h);
        w = (f64::from(w) * k).floor() as u32;
        h = (f64::from(h) * k).floor() as u32;
    }
    let w = w.clamp(MIN.0, max.0) & !1;
    let h = h.clamp(MIN.1, max.1) & !1;
    (w, h)
}

/// Whether `display` (`:N`, `:N.S`) is the virtual display this host owns, named by
/// `CMUX_VIRTUAL_DISPLAY` in the host unit (`linux_host::setup::host_virtual_drop_in`).
pub fn is_own_virtual_display(display: &str, own: Option<&str>) -> bool {
    let number = |d: &str| -> Option<u32> {
        let rest = d.trim().strip_prefix("unix").unwrap_or(d.trim()).strip_prefix(':')?;
        rest.split('.').next()?.parse().ok()
    };
    match (number(display), own.and_then(number)) {
        (Some(a), Some(b)) => a == b,
        _ => false,
    }
}

/// The RandR mode timings of a `w` x `h` mode at 60 Hz named by [`mode_name`] (Xvfb takes any;
/// real outputs never see one, since only the virtual display is resized). `name_len` is the
/// name's length: CreateMode refuses a mode whose length is not its name's (BadName).
pub fn mode_info(w: u16, h: u16) -> x11rb::protocol::randr::ModeInfo {
    x11rb::protocol::randr::ModeInfo {
        id: 0,
        width: w,
        height: h,
        dot_clock: u32::from(w) * u32::from(h) * 60,
        hsync_start: w,
        hsync_end: w,
        htotal: w,
        hskew: 0,
        vsync_start: h,
        vsync_end: h,
        vtotal: h,
        name_len: mode_name(w, h).len() as u16,
        mode_flags: 0u32.into(),
    }
}

/// The mode's name: `cmux-WxH`.
pub fn mode_name(w: u16, h: u16) -> String {
    format!("cmux-{w}x{h}")
}

/// Sets the X screen of `display` to `size` with RandR, creating the mode when the output lacks
/// one of that size. Returns the size it had (unchanged when it already was `size`).
pub fn set_size(display: &str, size: (u32, u32)) -> crate::Res<(u32, u32)> {
    use x11rb::connection::Connection as _;
    use x11rb::protocol::randr::{ConnectionExt as _, Rotation};
    let (conn, screen_num) = x11rb::connect(Some(display))?;
    let screen = &conn.setup().roots[screen_num];
    let root = screen.root;
    let before = (u32::from(screen.width_in_pixels), u32::from(screen.height_in_pixels));
    let range = conn.randr_get_screen_size_range(root)?.reply()?;
    let w = size.0.clamp(u32::from(range.min_width), u32::from(range.max_width)) as u16;
    let h = size.1.clamp(u32::from(range.min_height), u32::from(range.max_height)) as u16;
    if (u32::from(w), u32::from(h)) == before {
        return Ok(before);
    }
    let res = conn.randr_get_screen_resources_current(root)?.reply()?;
    let output = *res.outputs.first().ok_or("the X screen has no RandR output")?;
    let info = conn.randr_get_output_info(output, res.config_timestamp)?.reply()?;
    let crtc = if info.crtc != 0 {
        info.crtc
    } else {
        *res.crtcs.first().ok_or("the X screen has no RandR crtc")?
    };
    let mode = match res.modes.iter().find(|m| (m.width, m.height) == (w, h)) {
        Some(m) => m.id,
        None => {
            let name = mode_name(w, h);
            conn.randr_create_mode(root, mode_info(w, h), name.as_bytes())?.reply()?.mode
        }
    };
    if !info.modes.contains(&mode) {
        conn.randr_add_output_mode(output, mode)?.check()?;
    }
    // The crtc off, the screen to its new size, the crtc on in the new mode: the order xrandr
    // uses, since a screen cannot shrink under a crtc that still spans the old size.
    let ts = res.config_timestamp;
    conn.randr_set_crtc_config(crtc, 0, ts, 0, 0, 0, Rotation::ROTATE0, &[])?.reply()?;
    // 96 dpi, as Xvfb reports by default.
    let mm = |px: u16| (u32::from(px) * 254).div_ceil(960);
    conn.randr_set_screen_size(root, w, h, mm(w), mm(h))?.check()?;
    conn.randr_set_crtc_config(crtc, 0, ts, 0, 0, mode, Rotation::ROTATE0, &[output])?.reply()?;
    conn.flush()?;
    Ok(before)
}

/// Fits this host's virtual display to the viewer's pane before a session opens its capture.
/// `Some(size it had)` whenever `display` is the host's own virtual display, so the session
/// puts it back with [`restore`] after it, also after a resize while it ran (cap `view.resize`,
/// `stream_resize.rs`); `None` for any other display, which is never resized. Without a pane
/// size the display keeps its size; a failure is logged and the session streams it as it is.
pub fn fit_for_session(display: &str, view_size: Option<&str>) -> Option<(u32, u32)> {
    let own = std::env::var(crate::linux_host::VIRTUAL_DISPLAY_ENV).ok();
    if !is_own_virtual_display(display, own.as_deref()) {
        return None;
    }
    let Some(view) = view_size.and_then(ViewSize::parse) else {
        return screen_size(display).ok();
    };
    let size = target(view, MAX);
    let started = std::time::Instant::now();
    match set_size(display, size) {
        Ok(before) => {
            if before != size {
                eprintln!(
                    "rd-host: the virtual display {display} fits the viewer's pane: {}x{} -> {}x{} ({} ms)",
                    before.0,
                    before.1,
                    size.0,
                    size.1,
                    started.elapsed().as_millis()
                );
            }
            Some(before)
        }
        Err(e) => {
            eprintln!("rd-host: the virtual display {display} kept its size: {e}");
            screen_size(display).ok()
        }
    }
}

/// The X screen's size on `display`.
pub fn screen_size(display: &str) -> crate::Res<(u32, u32)> {
    use x11rb::connection::Connection as _;
    let (conn, n) = x11rb::connect(Some(display))?;
    let s = &conn.setup().roots[n];
    Ok((u32::from(s.width_in_pixels), u32::from(s.height_in_pixels)))
}

/// Puts the virtual display back to `size` after the session that resized it.
pub fn restore(display: &str, size: (u32, u32)) {
    if let Err(e) = set_size(display, size) {
        eprintln!("rd-host: the virtual display {display} kept the session's size: {e}");
    }
}

#[cfg(test)]
#[path = "x11_fit_tests.rs"]
mod tests;
