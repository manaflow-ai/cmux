//! The whole handoff in one process: host and app on two threads, real mach ports and real
//! IOSurfaces. Pixels the app writes are the pixels the host reads, with no copy between.

use super::*;
use crate::proto::{EVENT_CLOSE, EVENT_KEY, EVENT_RESIZE, Event, HELLO_RESIZABLE};
use std::sync::Arc;

/// A sandboxed or bootstrap-less runner refuses the check-in: skip, saying so, rather than fail.
fn host_or_skip(pane: (u32, u32), buffers: usize) -> Option<Arc<Host>> {
    match Host::new(pane, buffers) {
        Ok(h) => Some(Arc::new(h)),
        Err(e) => {
            eprintln!("skipped: bootstrap check-in refused here ({e})");
            None
        }
    }
}

fn host_events(host: &Host, n: usize) -> Vec<HostEvent> {
    (0..n).filter_map(|_| host.poll(5000).expect("poll")).collect()
}

#[test]
fn app_draws_into_the_surface_the_host_shows() {
    let Some(host) = host_or_skip((800, 500), 3) else { return };
    let service = host.service().to_owned();
    let app = std::thread::spawn(move || {
        let mut client = Client::connect(Some(&service), 64, 32, 0).expect("connect");
        assert_eq!(client.size(), (64, 32));
        for frame in 0u8..3 {
            let t = client.begin_frame(false).expect("buffer");
            assert_eq!(t.bytes_per_row, 64 * 4);
            // SAFETY: the locked surface holds height * bytes_per_row bytes.
            let px = unsafe {
                std::slice::from_raw_parts_mut(
                    t.pixels.cast::<u8>(),
                    t.bytes_per_row * t.height as usize,
                )
            };
            px.fill(frame + 1);
            client.end_frame().expect("frame");
        }
        client
    });
    let events = host_events(&host, 4);
    let HostEvent::Connected { width, height, generation, .. } = events[0] else {
        panic!("{events:?}")
    };
    // Not resizable: the app's size, not the pane's.
    assert_eq!((width, height), (64, 32));
    let mut indices = Vec::new();
    for (i, e) in events[1..].iter().enumerate() {
        let HostEvent::Frame { generation: g, index, seq, drawn_at, received_at } = *e else {
            panic!("{e:?}")
        };
        assert_eq!(g, generation);
        assert_eq!(seq, i as u64 + 1);
        assert!(received_at >= drawn_at);
        let surface = host.buffer(g, index).expect("buffer");
        let base = surface.lock();
        // SAFETY: one byte of the locked surface.
        let first = unsafe { *base.cast::<u8>() };
        surface.unlock();
        assert_eq!(first, i as u8 + 1, "frame {i} reads what the app drew");
        indices.push(index);
    }
    // Round robin over three buffers.
    assert_eq!(indices, vec![0, 1, 2]);
    drop(app.join().expect("app"));
    assert_eq!(host.poll(5000).expect("poll"), Some(HostEvent::Disconnected));
}

#[test]
fn input_goes_out_and_resize_makes_a_new_generation() {
    let Some(host) = host_or_skip((300, 200), 2) else { return };
    let service = host.service().to_owned();
    let (tx, rx) = std::sync::mpsc::channel::<Event>();
    let app = std::thread::spawn(move || {
        let mut client = Client::connect(Some(&service), 10, 10, HELLO_RESIZABLE).expect("connect");
        assert_eq!(client.size(), (300, 200));
        loop {
            let Some(e) = client.next_event(5000) else { panic!("no event") };
            tx.send(e).ok();
            if e.kind == EVENT_RESIZE {
                assert_eq!(client.size(), (e.x as u32, e.y as u32));
                let t = client.begin_frame(false).expect("buffer");
                assert_eq!((t.width, t.height), (640, 360));
                client.end_frame().expect("frame");
            }
            if e.kind == EVENT_CLOSE {
                break;
            }
        }
    });
    let Some(HostEvent::Connected { generation, .. }) = host.poll(5000).expect("poll") else {
        panic!()
    };
    host.send(&Event { kind: EVENT_KEY, code: 0x7e, down: 1, ..Event::default() }).expect("send");
    let key = rx.recv().expect("key");
    assert_eq!((key.kind, key.code, key.down), (EVENT_KEY, 0x7e, 1));
    assert!(key.sent_at > 0);

    let next = host.resize(640, 360).expect("resize").expect("resizable app");
    assert!(next > generation);
    assert_eq!(host.resize(640, 360).expect("resize"), None, "same size: no new generation");
    let resize = rx.recv().expect("resize");
    assert_eq!((resize.kind, resize.x, resize.y), (EVENT_RESIZE, 640.0, 360.0));
    let Some(HostEvent::Frame { generation: g, .. }) = host.poll(5000).expect("poll") else {
        panic!()
    };
    assert_eq!(g, next);
    // The old generation goes once the new one has a frame.
    assert!(host.buffer(generation, 0).is_none());

    host.send(&Event { kind: EVENT_CLOSE, ..Event::default() }).expect("close");
    app.join().expect("app");
}

#[test]
fn an_app_with_no_pane_gets_an_error_not_a_hang() {
    let t = std::time::Instant::now();
    assert!(Client::connect(Some("com.cmux.app-surface.nobody.0"), 1, 1, 0).is_err());
    assert!(t.elapsed() < std::time::Duration::from_secs(2));
}
