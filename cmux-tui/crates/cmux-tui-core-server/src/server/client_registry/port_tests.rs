use std::hint::black_box;
use std::sync::Arc;
use std::time::Instant;

use super::ClientRegistry;
use cmux_tui_core::SurfaceId;
use cmux_tui_core::clients_port::ClientsPort;

const CALLS: u32 = 1_000_000;
/// A busy daemon: the app's windows, a phone and a few CLI or agent connections on each of 8 terminals.
const SURFACES: SurfaceId = 8;
const CLIENTS_PER_SURFACE: usize = 4;

/// A registry with `SURFACES * CLIENTS_PER_SURFACE` attached clients, and each (client, surface) pair.
fn busy_registry() -> (Arc<ClientRegistry>, Vec<(u64, SurfaceId)>) {
    let registry = Arc::new(ClientRegistry::new(
        Arc::new(cmux_tui_core::rds_switch::InputLaneSwitch::from_env()),
        Arc::default(),
        Arc::default(),
    ));
    let mut pairs = Vec::new();
    for surface in 1..=SURFACES {
        for _ in 0..CLIENTS_PER_SURFACE {
            pairs.push((registry.attach_test_stream(surface), surface));
        }
    }
    (registry, pairs)
}

fn ns_per_call(mut call: impl FnMut(u32)) -> f64 {
    let start = Instant::now();
    for i in 0..CALLS {
        call(i);
    }
    start.elapsed().as_nanos() as f64 / f64::from(CALLS)
}

/// The same four calls on the concrete table (how `server` calls it) and through the port (how the mux calls
/// it), so one harness reads both sides of the virtual call.
fn measure(
    direct: &ClientRegistry,
    port: &dyn ClientsPort,
    pairs: &[(u64, SurfaceId)],
) -> Vec<(&'static str, f64, f64)> {
    let pair = |i: u32| pairs[i as usize % pairs.len()];
    let size = |i: u32| (80 + (i % 2) as u16, 24);
    vec![
        (
            "attached_client_ids_for_surface",
            ns_per_call(|i| {
                black_box(direct.attached_client_ids_for_surface(pair(i).1));
            }),
            ns_per_call(|i| {
                black_box(port.attached_client_ids_for_surface(pair(i).1));
            }),
        ),
        (
            "is_attached_to",
            ns_per_call(|i| {
                let (client, surface) = pair(i);
                black_box(direct.is_attached_to(client, surface));
            }),
            ns_per_call(|i| {
                let (client, surface) = pair(i);
                black_box(port.is_attached_to(client, surface));
            }),
        ),
        (
            "record_size",
            ns_per_call(|i| {
                let ((client, surface), (cols, rows)) = (pair(i), size(i));
                let _ = black_box(direct.record_size(client, surface, cols, rows));
            }),
            ns_per_call(|i| {
                let ((client, surface), (cols, rows)) = (pair(i), size(i));
                let _ = black_box(port.record_size(client, surface, cols, rows));
            }),
        ),
        (
            "sizing_identity",
            ns_per_call(|i| {
                black_box(direct.sizing_identity(pair(i).0));
            }),
            ns_per_call(|i| {
                black_box(port.sizing_identity(pair(i).0));
            }),
        ),
    ]
}

#[test]
#[ignore = "timing: cargo test -p cmux-tui-core --release clients_port_dispatch_cost -- --ignored --nocapture"]
fn clients_port_dispatch_cost() {
    let (registry, pairs) = busy_registry();
    // Hidden from the optimizer, so the port's calls stay virtual as they are on the mux.
    let port: Arc<dyn ClientsPort> = black_box(Arc::clone(&registry) as Arc<dyn ClientsPort>);
    assert!(port.as_any().downcast_ref::<ClientRegistry>().is_some());
    let _warm = measure(&registry, port.as_ref(), &pairs);
    println!(
        "clients_port_dispatch_cost: {} clients on {SURFACES} surfaces, {CALLS} calls each",
        pairs.len()
    );
    for (method, direct_ns, port_ns) in measure(&registry, port.as_ref(), &pairs) {
        println!(
            "  {method}: direct {direct_ns:.1} ns/call, port {port_ns:.1} ns/call ({:+.1} ns)",
            port_ns - direct_ns
        );
    }
}
