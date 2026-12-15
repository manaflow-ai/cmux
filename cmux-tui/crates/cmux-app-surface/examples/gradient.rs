//! A resizable test app: draws a moving gradient into whatever surface the pane hands it and
//! paints a white square while a key is down. `CMUX_APP_SURFACE=... app-surface-gradient`.

#[cfg(target_os = "macos")]
fn main() {
    use cmux_app_surface::mac::Client;
    use cmux_app_surface::proto::{EVENT_CLOSE, EVENT_KEY, HELLO_RESIZABLE};
    let mut client = match Client::connect(None, 640, 400, HELLO_RESIZABLE) {
        Ok(c) => c,
        Err(e) => {
            eprintln!("app-surface-gradient: no pane to draw into ({e}); set CMUX_APP_SURFACE");
            std::process::exit(2);
        }
    };
    let mut key_down = false;
    let mut t: u32 = 0;
    loop {
        while let Some(e) = client.next_event(0) {
            match e.kind {
                EVENT_KEY => key_down = e.down != 0,
                EVENT_CLOSE => return,
                _ => {}
            }
        }
        let Ok(target) = client.begin_frame(false) else {
            std::thread::sleep(std::time::Duration::from_millis(1));
            continue;
        };
        for y in 0..target.height as usize {
            // SAFETY: row y of the locked surface.
            let row = unsafe {
                std::slice::from_raw_parts_mut(
                    target.pixels.cast::<u8>().add(y * target.bytes_per_row),
                    target.width as usize * 4,
                )
            };
            for (x, px) in row.chunks_exact_mut(4).enumerate() {
                let on = key_down && x < 64 && y < 64;
                px.copy_from_slice(&if on {
                    [255, 255, 255, 255]
                } else {
                    [(x as u32 + t) as u8, y as u8, (t / 2) as u8, 255]
                });
            }
        }
        if client.end_frame().is_err() {
            return;
        }
        t = t.wrapping_add(3);
        std::thread::sleep(std::time::Duration::from_millis(8));
    }
}

#[cfg(not(target_os = "macos"))]
fn main() {
    eprintln!("app-surface-gradient: macOS only");
}
