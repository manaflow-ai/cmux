use super::*;
use cmux_rd_proto::{encode_stream_frame, StreamDeframer, STREAM_CONTROL, STREAM_DATAGRAM};
use std::net::TcpListener;
use std::time::{Duration, Instant};

/// The stream carrier bytes of `{"t":"stop"}` then a 3-byte datagram. The
/// same vector is pinned in cmux-rd-proto's tests/wire.rs, so the host's
/// framing and the viewer's (cmux-rd-ffi through cmux-rd-proto) cannot drift.
const GOLDEN: &[u8] = &[
    1, 12, 0, 0, 0, b'{', b'"', b't', b'"', b':', b'"', b's', b't', b'o', b'p', b'"', b'}', 2, 3,
    0, 0, 0, 7, 7, 7,
];

fn pair() -> (TcpStream, TcpStream) {
    let listener = TcpListener::bind("127.0.0.1:0").expect("bind");
    let client = TcpStream::connect(listener.local_addr().expect("addr")).expect("connect");
    let (server, _) = listener.accept().expect("accept");
    (client, server)
}

#[test]
fn host_writes_the_golden_bytes_and_proto_reads_them() {
    let (mut tx, mut rx) = pair();
    write_frame(&mut tx, FRAME_CONTROL, br#"{"t":"stop"}"#).expect("control");
    write_frame(&mut tx, FRAME_DATAGRAM, &[7, 7, 7]).expect("datagram");
    drop(tx);
    let mut bytes = Vec::new();
    rx.read_to_end(&mut bytes).expect("read");
    assert_eq!(bytes, GOLDEN);
    let mut d = StreamDeframer::default();
    d.extend(&bytes);
    assert_eq!(d.next_frame().expect("frame"), Some((STREAM_CONTROL, br#"{"t":"stop"}"#.to_vec())));
    assert_eq!(d.next_frame().expect("frame"), Some((STREAM_DATAGRAM, vec![7, 7, 7])));
    assert_eq!(d.next_frame().expect("end"), None);
}

#[test]
fn proto_writes_the_golden_bytes_and_the_host_reads_them() {
    let mut bytes = Vec::new();
    encode_stream_frame(STREAM_CONTROL, br#"{"t":"stop"}"#, &mut bytes).expect("control");
    encode_stream_frame(STREAM_DATAGRAM, &[7, 7, 7], &mut bytes).expect("datagram");
    assert_eq!(bytes, GOLDEN);
    let (mut tx, mut rx) = pair();
    tx.write_all(&bytes).expect("write");
    rx.set_nonblocking(true).expect("nonblocking");
    let mut reader = FrameReader::default();
    let mut frames = Vec::new();
    let deadline = Instant::now() + Duration::from_secs(5);
    while frames.len() < 2 && Instant::now() < deadline {
        reader.fill(&mut rx).expect("fill");
        while let Some(frame) = reader.next().expect("next") {
            frames.push(frame);
        }
        // Test-only wait for loopback delivery.
        std::thread::sleep(Duration::from_millis(5));
    }
    assert_eq!(
        frames,
        vec![(FRAME_CONTROL, br#"{"t":"stop"}"#.to_vec()), (FRAME_DATAGRAM, vec![7, 7, 7])]
    );
}

#[test]
fn write_frame_and_control_handle_small_and_large_payloads_with_cursor_compaction() -> io::Result<()>
{
    let (mut tx, mut rx) = pair();
    rx.set_nonblocking(true)?;
    let small = vec![0xab_u8; 64];
    let large = vec![0xcd_u8; 8_192];
    let big_control = Control::Ended { reason: "r".repeat(1_024) };

    write_control(&mut tx, &Control::Stop)?;
    write_frame(&mut tx, FRAME_DATAGRAM, &small)?;
    write_frame(&mut tx, FRAME_DATAGRAM, &large)?;
    write_control(&mut tx, &big_control)?;
    drop(tx);

    let mut reader = FrameReader::default();
    let mut got = Vec::new();
    let deadline = Instant::now() + Duration::from_secs(5);
    while got.len() < 4 && Instant::now() < deadline {
        match reader.fill(&mut rx) {
            Ok(()) => {}
            Err(e) if e.kind() == io::ErrorKind::UnexpectedEof => {}
            Err(e) => return Err(e),
        }
        while let Some((ty, payload)) = reader.next_ref()? {
            got.push((ty, payload.to_vec()));
        }
        if got.len() < 4 {
            std::thread::sleep(Duration::from_millis(2));
        }
    }
    assert_eq!(got.len(), 4);
    assert_eq!(
        got.first().map(|(ty, b)| (*ty, b.as_slice())),
        Some((FRAME_CONTROL, br#"{"t":"stop"}"#.as_slice()))
    );
    assert_eq!(
        got.get(1).map(|(ty, b)| (*ty, b.as_slice())),
        Some((FRAME_DATAGRAM, small.as_slice()))
    );
    assert_eq!(
        got.get(2).map(|(ty, b)| (*ty, b.as_slice())),
        Some((FRAME_DATAGRAM, large.as_slice()))
    );
    let expected_big = serde_json::to_vec(&big_control).map_err(io::Error::other)?;
    assert_eq!(
        got.get(3).map(|(ty, b)| (*ty, b.as_slice())),
        Some((FRAME_CONTROL, expected_big.as_slice()))
    );
    assert_eq!(reader.next_ref()?, None);
    Ok(())
}
#[test]
#[ignore]
fn ab_bench_w37() {
    use crate::scaled::Scale;
    use std::hint::black_box;
    use std::io::{self, Read, Write};
    use std::os::fd::{AsRawFd, RawFd};
    use std::time::{Duration, Instant};

    fn median_ms(mut samples: Vec<f64>) -> f64 {
        samples.sort_by(|a, b| a.total_cmp(b));
        samples[samples.len() / 2]
    }

    fn fnv1a(bytes: &[u8]) -> u64 {
        let mut h: u64 = 0xcbf2_9ce4_8422_2325;
        for &b in bytes {
            h ^= u64::from(b);
            h = h.wrapping_mul(0x0000_0100_0000_01b3);
        }
        h
    }

    struct SinkWriter {
        hash: u64,
        bytes: usize,
    }

    impl SinkWriter {
        fn new() -> Self {
            Self { hash: 0xcbf2_9ce4_8422_2325, bytes: 0 }
        }
    }

    impl Write for SinkWriter {
        fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
            for &b in buf {
                self.hash ^= u64::from(b);
                self.hash = self.hash.wrapping_mul(0x0000_0100_0000_01b3);
            }
            self.bytes += buf.len();
            Ok(buf.len())
        }
        fn flush(&mut self) -> io::Result<()> {
            Ok(())
        }
    }

    impl AsRawFd for SinkWriter {
        fn as_raw_fd(&self) -> RawFd {
            -1
        }
    }

    #[derive(Default)]
    struct OldFrameReader {
        buf: Vec<u8>,
    }

    impl OldFrameReader {
        fn fill<S: Read>(&mut self, s: &mut S) -> io::Result<()> {
            let mut chunk = [0u8; 65536];
            while self.buf.len() <= (1 << 20) + 5 {
                match s.read(&mut chunk) {
                    Ok(0) => return Err(io::Error::new(io::ErrorKind::UnexpectedEof, "eof")),
                    Ok(n) => self.buf.extend_from_slice(&chunk[..n]),
                    Err(e) if e.kind() == io::ErrorKind::WouldBlock => return Ok(()),
                    Err(e) => return Err(e),
                }
            }
            Ok(())
        }

        fn next(&mut self) -> io::Result<Option<(u8, Vec<u8>)>> {
            if self.buf.len() < 5 {
                return Ok(None);
            }
            let len =
                u32::from_le_bytes([self.buf[1], self.buf[2], self.buf[3], self.buf[4]]) as usize;
            if self.buf.len() < 5 + len {
                return Ok(None);
            }
            let ty = self.buf[0];
            let payload = self.buf[5..5 + len].to_vec();
            self.buf.drain(..5 + len);
            Ok(Some((ty, payload)))
        }
    }

    fn old_write_all_nb<S: Write + AsRawFd>(s: &mut S, mut bytes: &[u8]) -> io::Result<()> {
        let deadline = Instant::now() + Duration::from_secs(1);
        while !bytes.is_empty() {
            let left = deadline.saturating_duration_since(Instant::now());
            if left.is_zero() {
                return Err(io::Error::new(io::ErrorKind::TimedOut, "stalled"));
            }
            let n = s.write(bytes)?;
            bytes = &bytes[n..];
        }
        Ok(())
    }

    fn old_write_frame<S: Write + AsRawFd>(s: &mut S, ty: u8, payload: &[u8]) -> io::Result<()> {
        let mut out = Vec::with_capacity(5 + payload.len());
        out.push(ty);
        out.extend_from_slice(&(payload.len() as u32).to_le_bytes());
        out.extend_from_slice(payload);
        old_write_all_nb(s, &out)
    }

    fn old_write_control<S: Write + AsRawFd>(s: &mut S, c: &Control) -> io::Result<()> {
        let json = serde_json::to_vec(c).map_err(io::Error::other)?;
        old_write_frame(s, FRAME_CONTROL, &json)
    }

    fn old_scale_source(i: usize, picture: usize, stream: usize) -> f64 {
        let at = (i as f64 + 0.5) * picture as f64 / stream.max(1) as f64 - 0.5;
        at.clamp(0.0, picture.saturating_sub(1) as f64)
    }

    fn old_scale_at(
        picture: (usize, usize),
        stream: (usize, usize),
        plane: &[u8],
        stride: usize,
        channels: usize,
        x: usize,
        y: usize,
        c: usize,
    ) -> Option<u8> {
        let (sx, sy) =
            (old_scale_source(x, picture.0, stream.0), old_scale_source(y, picture.1, stream.1));
        let (x0, y0) = (sx.floor() as usize, sy.floor() as usize);
        let (x1, y1) =
            ((x0 + 1).min(picture.0.saturating_sub(1)), (y0 + 1).min(picture.1.saturating_sub(1)));
        let (fx, fy) = (sx - x0 as f64, sy - y0 as f64);
        let get = |px: usize, py: usize| -> Option<f64> {
            plane.get(py * stride + px * channels + c).map(|&v| f64::from(v))
        };
        let top = get(x0, y0)? * (1.0 - fx) + get(x1, y0)? * fx;
        let bottom = get(x0, y1)? * (1.0 - fx) + get(x1, y1)? * fx;
        Some((top * (1.0 - fy) + bottom * fy).round() as u8)
    }

    fn old_scale_rgb(picture: (usize, usize), stream: (usize, usize), rgb: &[u8]) -> Vec<u8> {
        let (w, h) = stream;
        let stride = picture.0 * 3;
        let mut out = Vec::with_capacity(w * h * 3);
        for y in 0..h {
            for x in 0..w {
                for c in 0..3 {
                    out.push(old_scale_at(picture, stream, rgb, stride, 3, x, y, c).unwrap_or(0));
                }
            }
        }
        out
    }

    struct ChunkSliceReader<'a> {
        data: &'a [u8],
        pos: usize,
    }

    impl Read for ChunkSliceReader<'_> {
        fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
            if self.pos >= self.data.len() {
                return Err(io::Error::new(io::ErrorKind::WouldBlock, "done"));
            }
            let n = (self.data.len() - self.pos).min(buf.len());
            buf[..n].copy_from_slice(&self.data[self.pos..self.pos + n]);
            self.pos += n;
            Ok(n)
        }
    }

    fn run_ab<F1, F2>(name: &str, rounds: usize, mut before: F1, mut after: F2)
    where
        F1: FnMut() -> u64,
        F2: FnMut() -> u64,
    {
        let b_chk = before();
        let a_chk = after();
        assert_eq!(b_chk, a_chk, "{name}: parity mismatch! before={b_chk:#x} after={a_chk:#x}");
        let mut before_ms = Vec::with_capacity(rounds);
        let mut after_ms = Vec::with_capacity(rounds);
        for r in 0..rounds {
            if r % 2 == 0 {
                let t0 = Instant::now();
                black_box(before());
                before_ms.push(t0.elapsed().as_secs_f64() * 1000.0);
                let t1 = Instant::now();
                black_box(after());
                after_ms.push(t1.elapsed().as_secs_f64() * 1000.0);
            } else {
                let t1 = Instant::now();
                black_box(after());
                after_ms.push(t1.elapsed().as_secs_f64() * 1000.0);
                let t0 = Instant::now();
                black_box(before());
                before_ms.push(t0.elapsed().as_secs_f64() * 1000.0);
            }
        }
        let b_med = median_ms(before_ms);
        let a_med = median_ms(after_ms);
        let speedup = b_med / a_med;
        let delta_pct = (a_med - b_med) / b_med * 100.0;
        println!(
            "{name:34} before={b_med:8.3}ms  after={a_med:8.3}ms  speedup={speedup:5.2}x  ({delta_pct:+6.1}%)  parity=OK"
        );
    }

    let rounds = 7;

    // 1. FrameReader burst drain (200 frames x 512B x 500 batches)
    {
        let mut wire = Vec::new();
        for i in 0..200u32 {
            let payload: Vec<u8> = (0..512).map(|j| ((i as usize + j) % 251) as u8).collect();
            wire.push(FRAME_DATAGRAM);
            wire.extend_from_slice(&(payload.len() as u32).to_le_bytes());
            wire.extend_from_slice(&payload);
        }
        let batches = 500;
        run_ab(
            "frame_reader_200x512b_500",
            rounds,
            || {
                let mut acc = 0u64;
                let mut r = OldFrameReader::default();
                for _ in 0..batches {
                    let mut src = ChunkSliceReader { data: black_box(&wire), pos: 0 };
                    r.fill(&mut src).expect("fill");
                    while let Some((ty, p)) = r.next().expect("next") {
                        acc ^= u64::from(ty) ^ fnv1a(&p);
                    }
                }
                acc
            },
            || {
                let mut acc = 0u64;
                let mut r = FrameReader::default();
                for _ in 0..batches {
                    let mut src = ChunkSliceReader { data: black_box(&wire), pos: 0 };
                    r.fill(&mut src).expect("fill");
                    while let Some((ty, p)) = r.next_ref().expect("next") {
                        acc ^= u64::from(ty) ^ fnv1a(p);
                    }
                }
                acc
            },
        );
    }

    // 2. write_frame 1200B video datagrams x 200k
    {
        let dgram: Vec<u8> = (0..1200).map(|i| (i % 251) as u8).collect();
        let iters = 200_000;
        run_ab(
            "write_frame_1200b_200k",
            rounds,
            || {
                let mut w = SinkWriter::new();
                for _ in 0..iters {
                    old_write_frame(&mut w, FRAME_DATAGRAM, black_box(&dgram)).expect("write");
                }
                w.hash ^ (w.bytes as u64)
            },
            || {
                let mut w = SinkWriter::new();
                for _ in 0..iters {
                    write_frame(&mut w, FRAME_DATAGRAM, black_box(&dgram)).expect("write");
                }
                w.hash ^ (w.bytes as u64)
            },
        );
    }

    // 3. write_control x 200k
    {
        let ctrl = Control::Ended { reason: "viewer closed".into() };
        let iters = 200_000;
        run_ab(
            "write_control_200k",
            rounds,
            || {
                let mut w = SinkWriter::new();
                for _ in 0..iters {
                    old_write_control(&mut w, black_box(&ctrl)).expect("write");
                }
                w.hash ^ (w.bytes as u64)
            },
            || {
                let mut w = SinkWriter::new();
                for _ in 0..iters {
                    write_control(&mut w, black_box(&ctrl)).expect("write");
                }
                w.hash ^ (w.bytes as u64)
            },
        );
    }

    // 4. Scale::rgb (640x360 -> 1280x720 x 10 frames)
    {
        let (pw, ph) = (640, 360);
        let (sw, sh) = (1280, 720);
        let src: Vec<u8> = (0..pw * ph * 3).map(|i| ((i * 19 + 7) % 256) as u8).collect();
        let scale = Scale::new((pw, ph), (sw, sh));
        let frames = 10;
        run_ab(
            "scale_rgb_720p_10frames",
            rounds,
            || {
                let mut acc = 0u64;
                for _ in 0..frames {
                    let out = old_scale_rgb((pw, ph), (sw, sh), black_box(&src));
                    acc ^= fnv1a(&out);
                }
                acc
            },
            || {
                let mut acc = 0u64;
                for _ in 0..frames {
                    let (_, _, out) = scale.rgb(black_box(&src));
                    acc ^= fnv1a(&out);
                }
                acc
            },
        );
    }

    // 5. SocketCarrier::receive stream-mode idle wake x 50k (reused/lazy udp_buf vs 64 KiB alloc/wake)
    {
        use crate::carrier::{Carrier, SocketCarrier};
        struct EmptyStream;
        impl Read for EmptyStream {
            fn read(&mut self, _buf: &mut [u8]) -> io::Result<usize> {
                Err(io::Error::new(io::ErrorKind::WouldBlock, "empty"))
            }
        }
        impl Write for EmptyStream {
            fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
                Ok(buf.len())
            }
            fn flush(&mut self) -> io::Result<()> {
                Ok(())
            }
        }
        impl AsRawFd for EmptyStream {
            fn as_raw_fd(&self) -> RawFd {
                -1
            }
        }
        let iters = 20_000;
        run_ab(
            "socket_carrier_idle_wake_20k",
            rounds,
            || {
                let mut acc = 0u64;
                let mut stream = EmptyStream;
                let mut reader = OldFrameReader::default();
                let mut out = Vec::new();
                for _ in 0..iters {
                    reader.fill(&mut stream).expect("fill");
                    let buf = black_box(vec![0u8; 65_536]);
                    acc ^= buf.len() as u64 ^ (out.len() as u64);
                    out.clear();
                }
                acc
            },
            || {
                let mut acc = 0u64;
                let mut stream = EmptyStream;
                let mut reader = FrameReader::default();
                let mut carrier =
                    SocketCarrier::new(&mut stream, &mut reader, None, DatagramOut::Stream);
                let mut out = Vec::new();
                for _ in 0..iters {
                    carrier.receive(&mut out).expect("recv");
                    acc ^= 65_536_u64 ^ (out.len() as u64);
                    out.clear();
                }
                acc
            },
        );
    }
}
