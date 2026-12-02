use super::*;

#[test]
fn typing_into_htop_fits_once_and_the_next_htop_fits_at_once() {
    let projection = Arc::new(TerminalProjection::new(120, 40));
    projection.set_viewport(54, 38);
    let policy = TerminalFitPolicy::new(Vec::new());
    projection.feed(b"$ ".to_vec(), true);
    assert!(!policy.observe(projection.clone(), "zsh".into()).is_tui);
    projection.feed(b"\x1b]2;htop\x07\x1b[?1049h\x1b[Hhtop".to_vec(), true);
    let entered = policy.observe(projection.clone(), "zsh".into());
    assert!(entered.is_tui && !entered.claims);
    assert_eq!(entered.program.as_deref(), Some("htop"));
    assert!(!policy.typed(b"\x1b[B\x1b[B".to_vec()).claims);
    let fit = policy.typed(b"/cla".to_vec());
    assert!(fit.claims && fit.changed && fit.remembered_changed);
    assert_eq!(policy.remembered(), ["htop"]);
    projection.feed(b"\x1b[?1049l\x1b]2;zsh\x07$ ".to_vec(), true);
    let exited = policy.observe(projection.clone(), "zsh".into());
    assert!(!exited.claims && exited.changed);
    // A new terminal (another page) remembers it.
    let next = TerminalFitPolicy::new(policy.remembered());
    projection.feed(b"\x1b]2;htop\x07\x1b[?1049h".to_vec(), true);
    let again = next.observe(projection, "zsh".into());
    assert!(again.claims && again.changed);
    assert_eq!(again.reason, TerminalFitReason::Remembered);
}

#[test]
fn an_inline_tui_is_a_hidden_cursor_under_a_named_program() {
    let projection = Arc::new(TerminalProjection::new(120, 40));
    projection.set_viewport(54, 38);
    let policy = TerminalFitPolicy::new(Vec::new());
    projection.feed(b"\x1b]0;\xe2\x9c\xb3 Claude Code\x07\x1b[?25l> ".to_vec(), true);
    let entered = policy.observe(projection, "zsh".into());
    assert!(entered.is_tui);
    assert_eq!(entered.program.as_deref(), Some("claude"));
    assert!(policy.typed(b"fix it".to_vec()).claims);
}

#[test]
fn zoom_round_trip() {
    let g =
        TerminalZoomGeometry { grid_width: 864.0, grid_height: 624.0, page_width: 378.0, page_height: 600.0 };
    let fit = terminal_zoom_initial(g);
    assert!((fit.scale - 378.0 / 864.0).abs() < 1e-9);
    let readable = terminal_zoom_toggle(g, fit, 100.0, 50.0);
    assert!((readable.scale - 1.0).abs() < 1e-9);
    let pinched = terminal_zoom_about(g, readable, 0.48, 0.0, 0.0);
    let snapped = terminal_zoom_snap(g, pinched, 0.0, 0.0);
    assert!((snapped.scale - fit.scale).abs() < 1e-9);
    assert_eq!(terminal_zoom_clamp(g, TerminalZoomState { scale: 1.0, pan_x: -5.0, pan_y: 1e9 }).pan_x, 0.0);
    assert!((terminal_zoom_fit_width_scale(g) - fit.scale).abs() < 1e-9);
    let shown = terminal_zoom_reveal(g, readable, 800.0, 0.0, 7.2, 15.6, 0.0);
    assert!(shown.pan_x > readable.pan_x);
}
