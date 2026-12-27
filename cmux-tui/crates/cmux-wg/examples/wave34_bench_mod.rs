use std::hint::black_box;
use std::time::Instant;

use crate::ultra::w34_bench_ops;
use crate::ultra_rs::{Shard, decode};
use crate::underlay_batch::{Mark, ReceiveBatch, SendBatch};

pub fn run_all() {
    let benches: [(&str, fn() -> (f64, u64)); 7] = [
        ("rs_encode_8x4_1300b", bench_rs_encode),
        ("rs_decode_8x4_4lost_1300b", bench_rs_decode),
        ("xor_encode_8x2_1300b", bench_xor_encode),
        ("xor_rebuild_whole_0lost", bench_xor_rebuild_whole),
        ("xor_rebuild_1lost_1300b", bench_xor_rebuild_1lost),
        ("kept_keep_steady_1300b", bench_kept_keep_steady),
        ("linux_sendmmsg_recvmmsg", bench_linux_batch_udp),
    ];
    for (name, f) in benches {
        let (ms, ck) = f();
        println!("{name}\t{ms:.3}\t{ck}");
    }
}

fn make_members(n: usize, len: usize) -> Vec<Vec<u8>> {
    (0..n)
        .map(|i| {
            (0..len)
                .map(|t| {
                    ((t.wrapping_mul(31).wrapping_add(i.wrapping_mul(7)).wrapping_add(1)) & 0xFF)
                        as u8
                })
                .collect()
        })
        .collect()
}

fn bench_rs_encode() -> (f64, u64) {
    let members = make_members(8, 1300);
    let iters = 1_500;
    let start = Instant::now();
    let mut ck = 0u64;
    for _ in 0..iters {
        let out = w34_bench_ops::rs_encode(&members, 8, 4);
        for p in &out {
            ck = ck.wrapping_add(p.len() as u64).wrapping_add(u64::from(*p.last().unwrap_or(&0)));
        }
        black_box(out);
    }
    (start.elapsed().as_secs_f64() * 1e3, ck)
}

fn bench_rs_decode() -> (f64, u64) {
    let members = make_members(8, 1300);
    let parities = w34_bench_ops::rs_encode(&members, 8, 4);
    let shards: Vec<Shard<'_>> = parities
        .iter()
        .enumerate()
        .map(|(j, p)| Shard { parity: j, code: [p[6], p[7]], body: &p[16..] })
        .collect();
    let received: Vec<(usize, &[u8])> = vec![
        (0, members[0].as_slice()),
        (2, members[2].as_slice()),
        (4, members[4].as_slice()),
        (6, members[6].as_slice()),
    ];
    let missing = [1usize, 3, 5, 7];
    let iters = 600;
    let start = Instant::now();
    let mut ck = 0u64;
    for _ in 0..iters {
        let rebuilt = decode(&shards, &received, &missing).expect("rs decode");
        for r in &rebuilt {
            ck = ck.wrapping_add(r.len() as u64).wrapping_add(u64::from(*r.last().unwrap_or(&0)));
        }
        black_box(rebuilt);
    }
    (start.elapsed().as_secs_f64() * 1e3, ck)
}

fn bench_xor_encode() -> (f64, u64) {
    let members = make_members(8, 1300);
    let iters = 15_000;
    let start = Instant::now();
    let mut ck = 0u64;
    for _ in 0..iters {
        let out = w34_bench_ops::xor_encode(&members, 8, 2);
        for p in &out {
            ck = ck.wrapping_add(p.len() as u64).wrapping_add(u64::from(*p.last().unwrap_or(&0)));
        }
        black_box(out);
    }
    (start.elapsed().as_secs_f64() * 1e3, ck)
}

fn bench_xor_rebuild_whole() -> (f64, u64) {
    let members = make_members(8, 1300);
    let (ms, ck) = w34_bench_ops::xor_rebuild_whole(&members, 150_000);
    (ms, ck)
}

fn bench_xor_rebuild_1lost() -> (f64, u64) {
    let members = make_members(8, 1300);
    let (ms, ck) = w34_bench_ops::xor_rebuild_1lost(&members, 30_000);
    (ms, ck)
}

fn bench_kept_keep_steady() -> (f64, u64) {
    let members = make_members(16, 1300);
    let (ms, ck) = w34_bench_ops::kept_keep_steady(&members, 80_000);
    (ms, ck)
}

fn bench_linux_batch_udp() -> (f64, u64) {
    #[cfg(target_os = "linux")]
    {
        use std::net::UdpSocket;
        use std::os::fd::AsRawFd;

        let rx = UdpSocket::bind("127.0.0.1:0").expect("bind rx");
        rx.set_nonblocking(true).expect("nonblock rx");
        let dst = rx.local_addr().expect("rx addr");
        let tx = UdpSocket::bind("127.0.0.1:0").expect("bind tx");
        tx.set_nonblocking(true).expect("nonblock tx");

        let payload = vec![0x5Au8; 1200];
        let mut send_batch = SendBatch::default();
        let mut recv_batch = ReceiveBatch::default();
        let mut pop_buf = vec![0u8; 2048];
        let iters = 2_000;
        let start = Instant::now();
        let mut ck = 0u64;
        for _ in 0..iters {
            send_batch.clear();
            for _ in 0..8 {
                send_batch.push_marked(&payload, dst, Mark::Plain);
            }
            let sent = crate::underlay_batch::linux::send(tx.as_raw_fd(), &send_batch, 0)
                .expect("sendmmsg");
            ck = ck.wrapping_add(sent as u64);
            let mut got = 0usize;
            while got < sent {
                match crate::underlay_batch::linux::recv(rx.as_raw_fd(), &mut recv_batch) {
                    Ok(()) => {
                        while let Some((len, _)) = recv_batch.pop_into(&mut pop_buf) {
                            ck = ck.wrapping_add(len as u64);
                            got += 1;
                        }
                    }
                    Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                        std::thread::yield_now();
                    }
                    Err(e) => panic!("recvmmsg: {e}"),
                }
            }
        }
        (start.elapsed().as_secs_f64() * 1e3, ck)
    }
    #[cfg(not(target_os = "linux"))]
    {
        (0.0, 0)
    }
}
