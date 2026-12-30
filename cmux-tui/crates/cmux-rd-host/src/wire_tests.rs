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
fn frame_reader_compaction_preserves_split_header_and_payload_across_threshold() -> io::Result<()> {
    struct StepReader<'a> {
        data: &'a [u8],
        pos: usize,
        limit: usize,
    }

    impl Read for StepReader<'_> {
        fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
            if self.pos >= self.limit {
                return Err(io::Error::new(io::ErrorKind::WouldBlock, "paused"));
            }
            let n = (self.limit - self.pos).min(buf.len());
            if let (Some(dst), Some(src)) =
                (buf.get_mut(..n), self.data.get(self.pos..self.pos + n))
            {
                dst.copy_from_slice(src);
                self.pos += n;
                Ok(n)
            } else {
                Ok(0)
            }
        }
    }

    // Build 40 frames of 1024 bytes each (> 40 KiB, crossing COMPACT_THRESHOLD = 32 KiB).
    let mut wire = Vec::new();
    let mut expected = Vec::new();
    for i in 0..40_u8 {
        let payload = vec![i.wrapping_mul(7).wrapping_add(3); 1024];
        wire.push(FRAME_DATAGRAM);
        wire.extend_from_slice(&(payload.len() as u32).to_le_bytes());
        wire.extend_from_slice(&payload);
        expected.push(payload);
    }

    let mut reader = FrameReader::default();
    let mut decoded = Vec::new();
    let mut src = StepReader { data: &wire, pos: 0, limit: 0 };

    // 1. Feed 35 complete frames + 3 bytes of frame 36's header (> COMPACT_THRESHOLD with
    //    unread partial-header suffix), draining the first 35 frames so head > COMPACT_THRESHOLD.
    src.limit = 35 * (5 + 1024) + 3;
    reader.fill(&mut src)?;
    for _ in 0..35 {
        let Some((ty, payload)) = reader.next_ref()? else {
            return Err(io::Error::other("missing frame in first batch"));
        };
        assert_eq!(ty, FRAME_DATAGRAM);
        decoded.push(payload.to_vec());
    }
    // Partial header forces compaction on next_ref() with 3 unread suffix bytes preserved.
    assert_eq!(reader.next_ref()?, None);
    assert_eq!(reader.head, 0);
    assert_eq!(reader.buf.len(), 3);

    // 2. Feed remaining 2 bytes of frame 36's header + 200 bytes of its payload (mid-payload stop).
    src.limit += 2 + 200;
    reader.fill(&mut src)?;
    assert_eq!(reader.next_ref()?, None);

    // 3. Feed the rest of the wire stream and drain the remaining 5 frames.
    src.limit = wire.len();
    reader.fill(&mut src)?;
    while let Some((ty, payload)) = reader.next_ref()? {
        assert_eq!(ty, FRAME_DATAGRAM);
        decoded.push(payload.to_vec());
    }
    assert_eq!(decoded, expected);
    assert_eq!(reader.head, 0);
    assert!(reader.buf.is_empty());
    Ok(())
}
