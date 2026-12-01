use super::*;
use x11rb::connection::Connection as _;

fn view(width: u32, height: u32, scale: u32) -> ViewSize {
    ViewSize { width, height, scale } // struct-literal-ok: value type
}

#[test]
fn a_retina_pane_gets_a_desktop_of_its_size_in_points() {
    // A 1440 x 900 pt pane on a Retina display: 2880 x 1800 pixels, a 1440 x 900 desktop.
    assert_eq!(target(view(2880, 1800, 2), MAX), (1440, 900));
    // A 1x display: its pixels are its points.
    assert_eq!(target(view(2560, 1440, 1), MAX), (2560, 1440));
    // A scale of 0 (an older or broken viewer) reads as 1x.
    assert_eq!(target(view(1920, 1200, 0), MAX), (1920, 1200));
}

#[test]
fn the_desktop_is_even_bounded_and_keeps_the_panes_shape() {
    assert_eq!(target(view(2881, 1801, 1), MAX), (2880, 1800), "even, as 4:2:0 needs");
    assert_eq!(target(view(600, 400, 1), MAX), MIN, "a tiny pane gets the smallest desktop");
    // Wider than the framebuffer: both sides shrink by one factor, so the shape stays.
    let (w, h) = target(view(10240, 2880, 1), MAX);
    assert_eq!(w, 5120);
    assert_eq!(h, 1440);
    assert_eq!(target(view(0, 900, 1), MAX), DEFAULT, "no size: the default desktop");
}

#[test]
fn only_the_hosts_own_virtual_display_is_resized() {
    assert!(is_own_virtual_display(":99", Some(":99")));
    assert!(is_own_virtual_display(":99.0", Some(":99")));
    assert!(is_own_virtual_display("unix:99", Some(":99")));
    assert!(!is_own_virtual_display(":0", Some(":99")), "a person's desktop keeps its size");
    assert!(!is_own_virtual_display(":99", None), "no virtual display: nothing is resized");
    assert!(!is_own_virtual_display("host:99", Some(":99")));
}

#[test]
fn a_mode_is_named_and_timed_for_its_size() {
    let mode = mode_info(1440, 900);
    assert_eq!((mode.width, mode.height, mode.htotal, mode.vtotal), (1440, 900, 1440, 900));
    assert_eq!(mode.dot_clock, 1440 * 900 * 60);
    assert_eq!(mode_name(1440, 900), "cmux-1440x900");
    assert_eq!(usize::from(mode.name_len), "cmux-1440x900".len(), "CreateMode checks it");
}

/// The resize itself, on a scratch Xvfb started with the virtual display's framebuffer (skipped
/// where there is no Xvfb, as on a Mac).
#[test]
fn a_scratch_xvfb_takes_the_panes_size_and_gives_it_back() {
    let Some(xvfb) = std::env::split_paths(&std::env::var_os("PATH").unwrap_or_default())
        .map(|d| d.join("Xvfb"))
        .find(|p| p.is_file())
    else {
        eprintln!("no Xvfb: skipped");
        return;
    };
    let screen = format!("{}x{}x24", MAX.0, MAX.1);
    let mut child = std::process::Command::new(xvfb)
        .args(["-displayfd", "1", "-screen", "0", &screen, "-nolisten", "tcp", "-noreset"])
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::null())
        .spawn()
        .unwrap();
    let mut number = String::new();
    std::io::BufRead::read_line(
        &mut std::io::BufReader::new(child.stdout.take().unwrap()),
        &mut number,
    )
    .unwrap();
    let display = format!(":{}", number.trim());
    let size = |d: &str| {
        let (conn, n) = x11rb::connect(Some(d)).unwrap();
        let s = &conn.setup().roots[n];
        (u32::from(s.width_in_pixels), u32::from(s.height_in_pixels))
    };
    let result = (|| -> crate::Res<()> {
        assert_eq!(set_size(&display, DEFAULT)?, MAX, "Xvfb starts at its framebuffer");
        assert_eq!(size(&display), DEFAULT);
        let pane = target(view(2880, 1800, 2), MAX);
        assert_eq!(set_size(&display, pane)?, DEFAULT);
        assert_eq!(size(&display), (1440, 900));
        // The same size again changes nothing (and creates no second mode).
        assert_eq!(set_size(&display, pane)?, (1440, 900));
        set_size(&display, DEFAULT)?;
        assert_eq!(size(&display), DEFAULT);
        Ok(())
    })();
    let _ = child.kill();
    let _ = child.wait();
    result.unwrap();
}
