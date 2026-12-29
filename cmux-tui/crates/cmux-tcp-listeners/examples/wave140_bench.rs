use cmux_tcp_listeners::*;
use std::hint::black_box;
use std::time::Instant;

fn old_parse_pcblist64(data: &[u8]) -> Option<Vec<Listener>> {
    let trailer = data.len().checked_sub(XINPGEN_SIZE)?;
    if u32_at(data, 0)? as usize != XINPGEN_SIZE || u32_at(data, trailer)? as usize != XINPGEN_SIZE
    {
        return None;
    }
    let mut out = Vec::new();
    let mut at = XINPGEN_SIZE;
    while at < trailer {
        let end = at.checked_add(XTCPCB64_SIZE)?;
        if u32_at(data, at)? as usize != XTCPCB64_SIZE || end > trailer {
            return None;
        }
        let record = data.get(at..end)?;
        at = end;
        let vflag = *record.get(XT_VFLAG)?;
        if u32_at(record, XT_STATE)? as i32 != TCPS_LISTEN {
            continue;
        }
        let laddr = record.get(XT_LADDR..XT_LADDR.checked_add(16)?)?;
        let Some(addr) = local_addr(vflag, laddr) else { continue };
        let flags = u32_at(record, XT_FLAGS)? as i32;
        let dual =
            vflag & INP_IPV6 != 0 && (vflag & INP_IPV4 != 0 || flags & IN6P_IPV6_V6ONLY == 0);
        let port: [u8; 2] = record.get(XT_LPORT..XT_LPORT.checked_add(2)?)?.try_into().ok()?;
        out.push(Listener {
            addr,
            port: u16::from_be_bytes(port),
            uid: u32_at(record, XT_UID)?,
            v4_too: dual && addr.is_unspecified(),
        });
    }
    Some(out)
}

fn build_table(total: usize, listen_every: usize) -> Vec<u8> {
    let mut out = vec![0u8; XINPGEN_SIZE + total * XTCPCB64_SIZE + XINPGEN_SIZE];
    out[0..4].copy_from_slice(&(XINPGEN_SIZE as u32).to_le_bytes());
    let trailer = XINPGEN_SIZE + total * XTCPCB64_SIZE;
    out[trailer..trailer + 4].copy_from_slice(&(XINPGEN_SIZE as u32).to_le_bytes());
    for i in 0..total {
        let base = XINPGEN_SIZE + i * XTCPCB64_SIZE;
        out[base..base + 4].copy_from_slice(&(XTCPCB64_SIZE as u32).to_le_bytes());
        let state = if i % listen_every == 0 { TCPS_LISTEN } else { 4 };
        out[base + XT_STATE..base + XT_STATE + 4].copy_from_slice(&state.to_le_bytes());
        let port = 3000u16.wrapping_add((i as u16) % 64);
        out[base + XT_LPORT..base + XT_LPORT + 2].copy_from_slice(&port.to_be_bytes());
        if i % 3 == 0 {
            out[base + XT_VFLAG] = INP_IPV6;
        } else {
            out[base + XT_VFLAG] = INP_IPV4;
            out[base + XT_LADDR + 12..base + XT_LADDR + 16].copy_from_slice(&[127, 0, 0, 1]);
        }
        out[base + XT_UID..base + XT_UID + 4].copy_from_slice(&501u32.to_le_bytes());
    }
    out
}

fn run_ab<A, B, FA: FnMut() -> A, FB: FnMut() -> B>(
    name: &str,
    rounds: usize,
    iters: usize,
    mut before_fn: FA,
    mut after_fn: FB,
) {
    let mut b_ns = Vec::with_capacity(rounds);
    let mut a_ns = Vec::with_capacity(rounds);
    for r in 0..rounds {
        if r % 2 == 0 {
            let t = Instant::now();
            for _ in 0..iters { black_box(before_fn()); }
            b_ns.push(t.elapsed().as_nanos() as f64 / iters as f64);
            let t = Instant::now();
            for _ in 0..iters { black_box(after_fn()); }
            a_ns.push(t.elapsed().as_nanos() as f64 / iters as f64);
        } else {
            let t = Instant::now();
            for _ in 0..iters { black_box(after_fn()); }
            a_ns.push(t.elapsed().as_nanos() as f64 / iters as f64);
            let t = Instant::now();
            for _ in 0..iters { black_box(before_fn()); }
            b_ns.push(t.elapsed().as_nanos() as f64 / iters as f64);
        }
    }
    b_ns.sort_by(|x, y| x.total_cmp(y));
    a_ns.sort_by(|x, y| x.total_cmp(y));
    let bm = b_ns[rounds / 2];
    let am = a_ns[rounds / 2];
    println!("{name}: before={bm:.1} ns  after={am:.1} ns  speedup={:.2}x  delta={:+.1}%", bm / am, (am - bm) / bm * 100.0);
}

fn main() {
    let t_sparse = build_table(1024, 16); // 64 listeners among 1024 TCP sockets
    let t_dense = build_table(256, 2);    // 128 listeners among 256 TCP sockets
    assert_eq!(old_parse_pcblist64(&t_sparse), parse_pcblist64(&t_sparse));
    assert_eq!(old_parse_pcblist64(&t_dense), parse_pcblist64(&t_dense));
    run_ab(
        "parse_pcblist64 (1024 sockets, 64 LISTEN)",
        15,
        20_000,
        || old_parse_pcblist64(black_box(&t_sparse)),
        || parse_pcblist64(black_box(&t_sparse)),
    );
    run_ab(
        "parse_pcblist64 (256 sockets, 128 LISTEN)",
        15,
        20_000,
        || old_parse_pcblist64(black_box(&t_dense)),
        || parse_pcblist64(black_box(&t_dense)),
    );
}
