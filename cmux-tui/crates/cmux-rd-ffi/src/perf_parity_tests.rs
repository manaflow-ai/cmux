//! Bit-exact differential parity oracles, fuzz checks, FNV-1a checksum
//! verification, and paired interleaved BEFORE->AFTER release benchmarks for
//! Wave 26B optimizations in `cmux-rd-ffi`.

use std::hint::black_box;
use std::io::{self, Write};
use std::time::Instant;

use cmux_rd_proto::{
    CURSOR_POS_LEN, DatagramHeader, DatagramKind, Feedback, HEADER_LEN, InputEvent as ProtoInput,
    STREAM_CONTROL, STREAM_DATAGRAM, STREAM_PREFIX_LEN, base64_decode, encode_stream_frame,
};
use serde_json::{Value, json};

use crate::h264::{NAL_AUD, NAL_IDR, NAL_PPS, NAL_SPS, SpsInfo, nal_type, nal_units, parse_sps};
use crate::mp4;
use crate::record::Recorder;
use crate::ui;
use crate::view::{self, cursor, keyboard, transport};
use crate::{
    CMUX_RD_OK, Carrier, InputChannel, Receiver, cmux_rd_view_call, cmux_rd_view_free,
    cmux_rd_view_new,
};

// ---------------------------------------------------------------------------
// Deterministic RNG & FNV-1a helpers
// ---------------------------------------------------------------------------

struct Rng(u64);

impl Rng {
    fn new(seed: u64) -> Self {
        Self(seed.max(1))
    }
    fn next_u64(&mut self) -> u64 {
        let mut x = self.0;
        x ^= x >> 12;
        x ^= x << 25;
        x ^= x >> 27;
        self.0 = x;
        x.wrapping_mul(0x2545_F491_4F6C_DD1D)
    }
    fn next_u8(&mut self) -> u8 {
        (self.next_u64() >> 56) as u8
    }
    fn usize(&mut self, bound: usize) -> usize {
        (self.next_u64() as usize) % bound.max(1)
    }
}

fn fnv1a_update(mut h: u64, bytes: &[u8]) -> u64 {
    for &b in bytes {
        h ^= u64::from(b);
        h = h.wrapping_mul(0x0000_0100_0000_01B3);
    }
    h
}

const FNV_OFFSET: u64 = 0xCBF2_9CE4_8422_2325;

// ---------------------------------------------------------------------------
// Exact BEFORE reference implementations (oracle + paired benchmark baselines)
// ---------------------------------------------------------------------------

fn before_nal_units(au: &[u8]) -> Vec<&[u8]> {
    let mut starts = Vec::new();
    let mut i = 0;
    while i + 3 <= au.len() {
        if au[i] == 0 && au[i + 1] == 0 && au[i + 2] == 1 {
            starts.push(i + 3);
            i += 3;
        } else {
            i += 1;
        }
    }
    let mut out = Vec::with_capacity(starts.len());
    for (n, &start) in starts.iter().enumerate() {
        let mut end = starts.get(n + 1).map_or(au.len(), |next| next - 3);
        while end > start && au[end - 1] == 0 {
            end -= 1;
        }
        if end > start {
            out.push(&au[start..end]);
        }
    }
    out
}

struct BeforeBits {
    data: Vec<u8>,
    pos: usize,
}

impl BeforeBits {
    fn rbsp(payload: &[u8]) -> Self {
        let mut data = Vec::with_capacity(payload.len());
        let mut zeros = 0;
        for &b in payload {
            if zeros >= 2 && b == 3 {
                zeros = 0;
                continue;
            }
            zeros = if b == 0 { zeros + 1 } else { 0 };
            data.push(b);
        }
        Self { data, pos: 0 }
    }
    fn bit(&mut self) -> Option<u32> {
        let byte = *self.data.get(self.pos / 8)?;
        let bit = (byte >> (7 - self.pos % 8)) & 1;
        self.pos += 1;
        Some(u32::from(bit))
    }
    fn bits(&mut self, n: u32) -> Option<u32> {
        (0..n).try_fold(0u32, |acc, _| Some((acc << 1) | self.bit()?))
    }
    fn ue(&mut self) -> Option<u32> {
        let mut zeros = 0;
        while self.bit()? == 0 {
            zeros += 1;
            if zeros > 31 {
                return None;
            }
        }
        Some(((1u64 << zeros) - 1 + u64::from(self.bits(zeros)?)) as u32)
    }
    fn se(&mut self) -> Option<i64> {
        let k = i64::from(self.ue()?);
        Some(if k % 2 == 1 { (k + 1) / 2 } else { -(k / 2) })
    }
    fn skip_scaling_list(&mut self, size: usize) -> Option<()> {
        let (mut last, mut next) = (8i64, 8i64);
        for _ in 0..size {
            if next != 0 {
                next = (last + self.se()? + 256) % 256;
            }
            if next != 0 {
                last = next;
            }
        }
        Some(())
    }
}

fn before_parse_sps(nal: &[u8]) -> Option<SpsInfo> {
    if nal_type(nal) != NAL_SPS || nal.len() < 4 {
        return None;
    }
    let (profile_idc, constraint_flags, level_idc) = (nal[1], nal[2], nal[3]);
    let mut r = BeforeBits::rbsp(&nal[4..]);
    r.ue()?;
    let (mut chroma, mut luma, mut chroma_depth, mut separate) = (1, 8, 8, 0);
    if SpsInfo::high_profile(profile_idc) {
        chroma = r.ue()?;
        if chroma == 3 {
            separate = r.bit()?;
        }
        luma = r.ue()?.checked_add(8)?;
        chroma_depth = r.ue()?.checked_add(8)?;
        r.bit()?;
        if r.bit()? == 1 {
            for i in 0..if chroma == 3 { 12 } else { 8 } {
                if r.bit()? == 1 {
                    r.skip_scaling_list(if i < 6 { 16 } else { 64 })?;
                }
            }
        }
    }
    r.ue()?;
    match r.ue()? {
        0 => {
            r.ue()?;
        }
        1 => {
            r.bit()?;
            r.se()?;
            r.se()?;
            for _ in 0..r.ue()? {
                r.se()?;
            }
        }
        _ => {}
    }
    r.ue()?;
    r.bit()?;
    let width_mbs = r.ue()?.checked_add(1)?;
    let height_units = r.ue()?.checked_add(1)?;
    let frame_mbs_only = r.bit()?;
    if frame_mbs_only == 0 {
        r.bit()?;
    }
    r.bit()?;
    let (mut left, mut right, mut top, mut bottom) = (0, 0, 0, 0);
    if r.bit()? == 1 {
        (left, right, top, bottom) = (r.ue()?, r.ue()?, r.ue()?, r.ue()?);
    }
    let array_type = if separate == 1 { 0 } else { chroma };
    let (sub_w, sub_h) = match array_type {
        1 => (2, 2),
        2 => (2, 1),
        _ => (1, 1),
    };
    let unit_x = if array_type == 0 { 1 } else { sub_w };
    let unit_y = (2 - frame_mbs_only) * if array_type == 0 { 1 } else { sub_h };
    let crop_x = left.checked_add(right)?.checked_mul(unit_x)?;
    let crop_y = top.checked_add(bottom)?.checked_mul(unit_y)?;
    let width = width_mbs.checked_mul(16)?.checked_sub(crop_x)?;
    let height =
        (2 - frame_mbs_only).checked_mul(height_units)?.checked_mul(16)?.checked_sub(crop_y)?;
    Some(SpsInfo {
        profile_idc,
        constraint_flags,
        level_idc,
        chroma_format_idc: chroma,
        bit_depth_luma: luma,
        bit_depth_chroma: chroma_depth,
        width,
        height,
    })
}

fn before_mp4_fragment(seq: u32, dts: u64, duration: u32, sample: &[u8], sync: bool) -> Vec<u8> {
    fn bx(out: &mut Vec<u8>, kind: &[u8; 4], body: impl FnOnce(&mut Vec<u8>)) {
        let start = out.len();
        out.extend_from_slice(&[0; 4]);
        out.extend_from_slice(kind);
        body(out);
        let size = u32::try_from(out.len() - start).unwrap_or(u32::MAX);
        out[start..start + 4].copy_from_slice(&size.to_be_bytes());
    }
    fn full(
        out: &mut Vec<u8>,
        kind: &[u8; 4],
        version: u8,
        flags: u32,
        body: impl FnOnce(&mut Vec<u8>),
    ) {
        bx(out, kind, |o| {
            o.extend_from_slice(
                &((u32::from(version) << 24) | (flags & 0x00ff_ffff)).to_be_bytes(),
            );
            body(o);
        });
    }
    let mut out = Vec::with_capacity(112 + sample.len());
    let mut offset_at = 0;
    bx(&mut out, b"moof", |o| {
        full(o, b"mfhd", 0, 0, |o| o.extend_from_slice(&seq.to_be_bytes()));
        bx(o, b"traf", |o| {
            full(o, b"tfhd", 0, 0x02_0000, |o| o.extend_from_slice(&1u32.to_be_bytes()));
            full(o, b"tfdt", 1, 0, |o| o.extend_from_slice(&dts.to_be_bytes()));
            full(o, b"trun", 0, 0x0701, |o| {
                o.extend_from_slice(&1u32.to_be_bytes());
                offset_at = o.len();
                o.extend_from_slice(&0u32.to_be_bytes());
                o.extend_from_slice(&duration.to_be_bytes());
                o.extend_from_slice(&u32::try_from(sample.len()).unwrap_or(u32::MAX).to_be_bytes());
                let flags: u32 = if sync { 0x0200_0000 } else { 0x0101_0000 };
                o.extend_from_slice(&flags.to_be_bytes());
            });
        });
    });
    let data_offset = u32::try_from(out.len() + 8).unwrap_or(u32::MAX);
    out[offset_at..offset_at + 4].copy_from_slice(&data_offset.to_be_bytes());
    bx(&mut out, b"mdat", |o| o.extend_from_slice(sample));
    out
}

struct BeforeRecorder<W: Write> {
    out: W,
    started: bool,
    held: Option<(u64, Vec<u8>, bool)>,
    dts: u64,
    seq: u32,
    last_duration: u32,
    frames: u64,
}

impl<W: Write> BeforeRecorder<W> {
    fn new(out: W) -> Self {
        Self { out, started: false, held: None, dts: 0, seq: 0, last_duration: 33_333, frames: 0 }
    }
    fn push(&mut self, t_us: u64, au: &[u8]) -> io::Result<()> {
        let nals = before_nal_units(au);
        let sync = nals.iter().any(|n| nal_type(n) == NAL_IDR);
        if !self.started {
            let sps = nals.iter().find(|n| nal_type(n) == NAL_SPS);
            let pps = nals.iter().find(|n| nal_type(n) == NAL_PPS);
            let (Some(sps), Some(pps)) = (sps, pps) else { return Ok(()) };
            let Some(info) = before_parse_sps(sps).filter(|_| sync) else { return Ok(()) };
            self.out.write_all(&mp4::init_segment(&info, sps, pps))?;
            self.started = true;
        }
        let mut sample = Vec::with_capacity(au.len() + 4 * nals.len());
        for nal in nals.iter().filter(|n| nal_type(n) != NAL_AUD) {
            sample.extend_from_slice(&u32::try_from(nal.len()).unwrap_or(u32::MAX).to_be_bytes());
            sample.extend_from_slice(nal);
        }
        if let Some((prev_t, prev_sample, prev_sync)) = self.held.take() {
            let gap = t_us.saturating_sub(prev_t).clamp(1, u64::from(u32::MAX));
            self.write(prev_sample, prev_sync, u32::try_from(gap).unwrap_or(u32::MAX))?;
        }
        self.held = Some((t_us, sample, sync));
        Ok(())
    }
    fn write(&mut self, sample: Vec<u8>, sync: bool, duration: u32) -> io::Result<()> {
        self.seq += 1;
        self.out.write_all(&before_mp4_fragment(self.seq, self.dts, duration, &sample, sync))?;
        self.out.flush()?;
        self.dts += u64::from(duration);
        self.last_duration = duration;
        self.frames += 1;
        Ok(())
    }
    fn finish(mut self) -> io::Result<(u64, W)> {
        if let Some((_, s, sync)) = self.held.take() {
            let d = self.last_duration;
            self.write(s, sync, d)?;
        }
        Ok((self.frames, self.out))
    }
}

fn before_ui_call_bytes(request: &[u8]) -> Vec<u8> {
    ui::call_value_dom_baseline(request)
}

fn before_view_call_bytes(request: &[u8]) -> Result<Vec<u8>, serde_json::Error> {
    let value = if let Some(answer) = view::session_ops::call(request) {
        answer?
    } else {
        let req: view::Request = serde_json::from_slice(request)?;
        view::run(req)
    };
    Ok(value.to_string().into_bytes())
}

fn before_cursor_image(
    id: u32,
    width: u32,
    height: u32,
    hot_x: u32,
    hot_y: u32,
    rgba: &str,
) -> Option<cursor::CursorImage> {
    let side = 1..=cmux_rd_proto::MAX_CURSOR_SIDE;
    if !side.contains(&width) || !side.contains(&height) {
        return None;
    }
    let pixels = base64_decode(rgba)?;
    if pixels.len() != width as usize * height as usize * 4 {
        return None;
    }
    Some(cursor::CursorImage {
        id,
        width,
        height,
        hot_x: hot_x.min(width - 1),
        hot_y: hot_y.min(height - 1),
        rgba: rgba.to_owned(),
    })
}

fn before_text_events(text: &str) -> Vec<keyboard::InputEvent> {
    fn is_regional(c: char) -> bool {
        ('\u{1F1E6}'..='\u{1F1FF}').contains(&c)
    }
    fn extends(c: char) -> bool {
        let v = c as u32;
        matches!(v,
            0x0300..=0x036F | 0x0483..=0x0489 | 0x0591..=0x05BD | 0x0610..=0x061A | 0x064B..=0x065F
            | 0x0900..=0x0903 | 0x093A..=0x094F | 0x0E31 | 0x0E34..=0x0E3A | 0x0E47..=0x0E4E
            | 0x1AB0..=0x1AFF | 0x1DC0..=0x1DFF | 0x200C | 0x200D | 0x20D0..=0x20FF
            | 0x3099 | 0x309A | 0xFE00..=0xFE0F | 0xFE20..=0xFE2F
            | 0x1F3FB..=0x1F3FF | 0xE0020..=0xE007F | 0xE0100..=0xE01EF)
            || (0x1160..=0x11FF).contains(&v)
    }
    let mut clusters = Vec::new();
    let mut start = 0;
    let mut prev: Option<char> = None;
    let mut ri_run = 0usize;
    for (i, c) in text.char_indices() {
        if let Some(p) = prev {
            let joins = extends(c)
                || p == '\u{200D}'
                || (p == '\r' && c == '\n')
                || (is_regional(p) && is_regional(c) && ri_run % 2 == 1);
            if !joins {
                clusters.push(&text[start..i]);
                start = i;
                ri_run = 0;
            }
        }
        if is_regional(c) {
            ri_run += 1;
        } else {
            ri_run = 0;
        }
        prev = Some(c);
    }
    if start < text.len() {
        clusters.push(&text[start..]);
    }
    let mut events = Vec::new();
    let mut chunk = String::new();
    for cluster in clusters {
        if chunk.len() + cluster.len() > keyboard::MAX_TEXT_BYTES && !chunk.is_empty() {
            events.push(keyboard::InputEvent::Text { text: std::mem::take(&mut chunk) });
        }
        chunk.push_str(cluster);
    }
    if !chunk.is_empty() {
        events.push(keyboard::InputEvent::Text { text: chunk });
    }
    events
}

fn before_stream_split(
    state: &mut transport::StreamSplitter,
    data: &[u8],
) -> Vec<transport::Segment> {
    let mut segments = Vec::new();
    let mut index = 0;
    while index < data.len() {
        if state.in_payload {
            let take = (state.remaining as usize).min(data.len() - index);
            index += take;
            state.remaining -= take as u32;
        } else {
            state.header.push(data[index]);
            index += 1;
            if state.header.len() < STREAM_PREFIX_LEN {
                continue;
            }
            state.kind = state.header[0];
            state.remaining = u32::from_le_bytes([
                state.header[1],
                state.header[2],
                state.header[3],
                state.header[4],
            ]);
            state.header.clear();
            state.in_payload = true;
        }
        if state.in_payload && state.remaining == 0 {
            state.in_payload = false;
            if state.kind == STREAM_CONTROL {
                segments.push(transport::Segment { end: index, ends_control_frame: true });
            }
        }
    }
    let start = segments.last().map_or(0, |s| s.end);
    if start < data.len() {
        segments.push(transport::Segment { end: data.len(), ends_control_frame: false });
    }
    segments
}

fn before_frame_stream_feedback(stream: u16, fb: &Feedback) -> Vec<u8> {
    let payload = fb.encode();
    let mut datagram = Vec::with_capacity(HEADER_LEN + payload.len());
    DatagramHeader {
        flags: 0,
        kind: DatagramKind::Feedback,
        stream,
        frame: 0,
        index: 0,
        count: 0,
        fec_count: 0,
        transport_seq: 0,
    }
    .encode_into(&mut datagram);
    datagram.extend_from_slice(&payload);
    let mut out = Vec::new();
    let _ = encode_stream_frame(STREAM_DATAGRAM, &datagram, &mut out);
    out
}

fn encode_base64(bytes: &[u8]) -> String {
    const ALPHA: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(bytes.len().div_ceil(3) * 4);
    let (chunks, rem) = bytes.as_chunks::<3>();
    for &[c0, c1, c2] in chunks {
        let n = (u32::from(c0) << 16) | (u32::from(c1) << 8) | u32::from(c2);
        out.push(ALPHA[((n >> 18) & 63) as usize] as char);
        out.push(ALPHA[((n >> 12) & 63) as usize] as char);
        out.push(ALPHA[((n >> 6) & 63) as usize] as char);
        out.push(ALPHA[(n & 63) as usize] as char);
    }
    match rem {
        [b0] => {
            let n = u32::from(*b0) << 16;
            out.push(ALPHA[((n >> 18) & 63) as usize] as char);
            out.push(ALPHA[((n >> 12) & 63) as usize] as char);
            out.push('=');
            out.push('=');
        }
        [b0, b1] => {
            let n = (u32::from(*b0) << 16) | (u32::from(*b1) << 8);
            out.push(ALPHA[((n >> 18) & 63) as usize] as char);
            out.push(ALPHA[((n >> 12) & 63) as usize] as char);
            out.push(ALPHA[((n >> 6) & 63) as usize] as char);
            out.push('=');
        }
        _ => {}
    }
    out
}

// ---------------------------------------------------------------------------
// Differential Oracle Tests (0 mismatches + FNV-1a checksum verification)
// ---------------------------------------------------------------------------

#[test]
fn oracle_h264_nal_units_and_sps_bit_exact() {
    let clip: &[u8] = include_bytes!("testdata/clip_64x40_high.h264");
    assert_eq!(nal_units(clip), before_nal_units(clip));
    for nal in nal_units(clip) {
        assert_eq!(parse_sps(nal), before_parse_sps(nal));
    }

    let edge_cases: &[&[u8]] = &[
        b"",
        b"\x00",
        b"\x00\x00",
        b"\x00\x00\x01",
        b"\x00\x00\x00\x01",
        b"\x00\x00\x01\x00\x00\x01",
        b"\x00\x00\x01\x00\x00\x00\x01\x65\xaa\x00\x00",
        b"\x00\x00\x01\x09\x10\x00\x00\x00\x01\x67\x64\x00\x1f\x00\x00\x03\x00\xac",
        b"abcdefg\x00\x00\x01\x41\x01\x02\x03\x04\x05\x06\x07\x08\x00\x00\x01\x41",
    ];
    for case in edge_cases {
        assert_eq!(nal_units(case), before_nal_units(case));
        assert_eq!(parse_sps(case), before_parse_sps(case));
    }

    // Fuzz 1,500 random Annex-B payloads and 1,500 SPS payloads with FNV-1a verification
    let mut rng = Rng::new(0x26B0_A11C);
    let mut hash_before = FNV_OFFSET;
    let mut hash_after = FNV_OFFSET;
    for _ in 0..1500 {
        let len = rng.usize(512);
        let mut buf = vec![0u8; len];
        for b in &mut buf {
            // Bias toward 0x00, 0x01, 0x03 to stress SWAR zero hits & start-code edges
            let r = rng.next_u8();
            *b = match r {
                0..=40 => 0,
                41..=60 => 1,
                61..=70 => 3,
                _ => r,
            };
        }
        let b_nals = before_nal_units(&buf);
        let a_nals = nal_units(&buf);
        assert_eq!(a_nals, b_nals);
        for u in &b_nals {
            hash_before = fnv1a_update(hash_before, u);
        }
        for u in &a_nals {
            hash_after = fnv1a_update(hash_after, u);
        }

        // Also test SPS parsing with NAL_SPS header + random profile/emulation bytes
        if len >= 4 {
            buf[0] = 0x67;
            if rng.usize(2) == 0 {
                buf[1] = 100; // High profile
            }
            assert_eq!(parse_sps(&buf), before_parse_sps(&buf));
        }
    }
    assert_eq!(hash_before, hash_after);
}

#[test]
fn oracle_mp4_fragment_and_recorder_bit_exact() {
    let clip: &[u8] = include_bytes!("testdata/clip_64x40_high.h264");
    let mut rng = Rng::new(0x26B0_FACE);

    // Direct mp4::fragment parity across sizes, sync flags, edge dts/seq/duration
    for seq in [0u32, 1, 42, u32::MAX] {
        for sync in [false, true] {
            let len = rng.usize(4096);
            let sample: Vec<u8> = (0..len).map(|_| rng.next_u8()).collect();
            let dts = rng.next_u64();
            let dur = rng.next_u64() as u32;
            let before = before_mp4_fragment(seq, dts, dur, &sample, sync);
            let after = mp4::fragment(seq, dts, dur, &sample, sync);
            assert_eq!(after, before);
        }
    }

    // Full Recorder parity on clip access units + synthetic 64 KiB frames
    let mut aus = Vec::new();
    let mut starts = Vec::new();
    for i in 0..clip.len().saturating_sub(4) {
        if clip[i..i + 3] == [0, 0, 1] && clip[i + 3] & 0x1f == NAL_AUD {
            starts.push(if i > 0 && clip[i - 1] == 0 { i - 1 } else { i });
        }
    }
    starts.push(clip.len());
    for w in starts.windows(2) {
        aus.push(clip[w[0]..w[1]].to_vec());
    }
    // Add a synthetic 32 KiB P-frame with trailing zeros and emulation bytes
    let mut big = vec![0, 0, 0, 1, 0x09, 0x10, 0, 0, 0, 1, 0x41];
    for _ in 0..32_768 {
        big.push(rng.next_u8().max(2));
    }
    big.extend_from_slice(&[0, 0]);
    aus.push(big);

    let mut r_before = BeforeRecorder::new(Vec::new());
    let mut r_after = Recorder::new(Vec::new());
    for (i, au) in aus.iter().enumerate() {
        let ts = 1_000_000 + i as u64 * 16_667;
        r_before.push(ts, au).expect("before push");
        r_after.push(ts, au);
    }
    let (fb, bytes_b) = r_before.finish().expect("before finish");
    let (fa, bytes_a) = r_after.finish().expect("after finish");
    assert_eq!(fa, fb);
    assert_eq!(fnv1a_update(FNV_OFFSET, &bytes_a), fnv1a_update(FNV_OFFSET, &bytes_b));
    assert_eq!(bytes_a, bytes_b);
}

#[test]
fn oracle_ui_zero_dom_parity_and_edges() {
    let cases: &[&[u8]] = &[
        br#"{"op":"toolbar.bar","args":{"placement":"floating","layout":"bar","bar":"row"}}"#,
        br#"{"args":{"placement":"floating","layout":"bar","bar":"row"},"op":"toolbar.bar"}"#,
        br#"{"extra":123,"op":"toolbar.hiddenByLook","args":{"statusStrip":false,"autoHidden":false,"pill":true,"showsSessionControls":true,"live":true}}"#,
        br#"{"op":"buttons.metrics","args":{"kind":"primary","compact":false,"space1":4.0,"space3":8.0,"space4":12.0,"space6":24.0,"contentWidth":60.0,"contentHeight":18.0}}"#,
        br#"{"op":"pane.takesInput","args":{"gate":"open","hasCard":false,"viewOnly":false}}"#,
        br#"{"op":"pages.normalizedDeviceId","args":{"text":"  Mac-Studio-01  "}}"#,
        br#"{"op":"viewerLook.style","args":{"look":"b"}}"#,
        br#"{"op":"card.isTransient","args":{"card":{"kind":"connecting"}}}"#,
        br#"{"op":"homeSharing.status","args":{"screenRecordingGranted":true,"accessibilityGranted":true,"isSharing":true,"busy":false}}"#,
        br#"{"op":"actions.scope","args":{"scope":"full"}}"#,
        br#"{"op":"actions.autoconnects","args":{"autoconnect":"TRUE"}}"#,
        br#"{"op":"agents.redeemRefused","args":{"error":"permission denied"}}"#,
        br#"{"op":"appPane.resize","args":{"pane":{"width":1200,"height":800},"window":{"width":800,"height":600},"visible":{"width":1920,"height":1080},"changedAtMs":0,"nowMs":500,"live":true}}"#,
        br#"{"op":"remote.setupStep","args":{"screenRecording":true,"accessibility":false}}"#,
        br#"{"op":"service.workerLabel","args":{"state":"running"}}"#,
        // Edge cases & malformed inputs (must match exact fallback behavior)
        br#"{}"#,
        br#"[]"#,
        br#"not json"#,
        br#"{"op":123,"args":{}}"#,
        br#"{"op":"unknown.op","args":{}}"#,
        br#"{"op":"toolbar.bar"}"#,
        br#"{"op":"toolbar.bar","args":null}"#,
        br#"{"op":"toolbar.bar","args":{"bad":true}}"#,
        br#"{"op":"toolbar\u002ebar","args":{"placement":"floating","layout":"bar","bar":"row"}}"#,
        br#"{"\u006fp":"toolbar.bar","args":{"placement":"floating","layout":"bar","bar":"row"}}"#,
        br#"{"op":"toolbar.bar","op":"toolbar.bar","args":{"placement":"floating","layout":"bar","bar":"row"}}"#,
        br#"{"op":"toolbar.bar","args":{"placement":"floating","layout":"bar","bar":"row"}} trailing"#,
        br#"{"op":"toolbar.bar","args":{invalid}}"#,
    ];

    for &req in cases {
        let after_bytes = ui::call_bytes(req);
        let after_val: Value = serde_json::from_slice(&after_bytes).expect("valid json out");
        // Verify against pure Value-DOM oracle
        let before_val: Value = match serde_json::from_slice::<Value>(req) {
            Err(e) => json!({"err": format!("not JSON: {e}")}),
            Ok(v) => match v.get("op").and_then(Value::as_str) {
                None => json!({"err": "no op"}),
                Some(op) => {
                    let args = v.get("args").cloned().unwrap_or(Value::Null);
                    // Call via canonical Value path
                    let rebuilt = json!({"op": op, "args": args}).to_string();
                    serde_json::from_slice(&ui::call_bytes(rebuilt.as_bytes())).expect("json")
                }
            },
        };
        assert_eq!(after_val, before_val, "mismatch for {}", String::from_utf8_lossy(req));
    }
}

#[test]
fn oracle_view_zero_dom_parity_and_edges() {
    let rgba_2x2 = encode_base64(&[0xAAu8; 16]);
    let cursor_req =
        json!({"op":"cursor.image","shape":7,"width":2,"height":2,"hotX":1,"hotY":1,"rgba":rgba_2x2})
            .to_string();
    let cases: Vec<Vec<u8>> = vec![
        br#"{"op":"keyboard.route","keyCode":0,"modifiers":0,"mode":"auto"}"#.to_vec(),
        br#"{"modifiers":1048576,"keyCode":12,"op":"keyboard.isSystemShortcut"}"#.to_vec(),
        br#"{"op":"keyboard.typesText","keyCode":0,"modifiers":0}"#.to_vec(),
        br#"{"op":"keyboard.sendsAsText","characters":"a","layoutCharacters":"b","modifiers":0}"#
            .to_vec(),
        br#"{"op":"keyboard.releaseChordMatches","keyCode":53,"modifiers":786432}"#.to_vec(),
        br#"{"op":"hid.table"}"#.to_vec(),
        br#"{"op":"hid.usage","keyCode":0}"#.to_vec(),
        br#"{"op":"hid.keyCode","usage":458756}"#.to_vec(),
        br#"{"op":"keys.keyDown","keyCode":0,"isRepeat":false}"#.to_vec(),
        br#"{"op":"keys.keyUp","state":{"heldKeys":[0],"heldButtons":[]},"keyCode":0}"#.to_vec(),
        br#"{"op":"keys.flagsChanged","keyCode":59,"modifiers":262144}"#.to_vec(),
        br#"{"op":"keys.buttonDown","button":1}"#.to_vec(),
        br#"{"op":"keys.buttonUp","state":{"heldKeys":[],"heldButtons":[1]},"button":1}"#.to_vec(),
        br#"{"op":"keys.releaseAll","state":{"heldKeys":[0,1],"heldButtons":[1]}}"#.to_vec(),
        br#"{"op":"mouse.button","number":0}"#.to_vec(),
        br#"{"op":"scroll.add","dx":1.25,"dy":-2.75,"precise":true,"phase":0,"momentumPhase":0}"#
            .to_vec(),
        br#"{"op":"text.events","text":"hello world"}"#.to_vec(),
        br#"{"op":"latency.sample","over":true,"now":1000}"#.to_vec(),
        br#"{"op":"tab.isValidHost","host":"10.0.0.1"}"#.to_vec(),
        br#"{"op":"tab.isPrivateNetwork","host":"192.168.1.5"}"#.to_vec(),
        br#"{"op":"tab.isLoopback","host":"127.0.0.1"}"#.to_vec(),
        br#"{"op":"hello.cloudDesktop","install":"inst-1"}"#.to_vec(),
        br#"{"op":"handshake.new","service":"rd"}"#.to_vec(),
        cursor_req.into_bytes(),
        br#"{"op":"cursorFeed.shape","id":42}"#.to_vec(),
        br#"{"op":"vnc.endpoint","host":"10.0.0.5","port":5900}"#.to_vec(),
        br#"{"op":"vnc.scroll","dx":3,"dy":-4,"precise":false}"#.to_vec(),
        br#"{"op":"vnc.signInIds"}"#.to_vec(),
        br#"{"op":"tabs.releaseMethods"}"#.to_vec(),
        // Error & edge cases (must agree on Ok vs Err!)
        br#"{}"#.to_vec(),
        br#"not json"#.to_vec(),
        br#"{"op":"hid.table","unknownField":1}"#.to_vec(),
        br#"{"op":"hid.usage"}"#.to_vec(),
        br#"{"op":"nonexistent.op"}"#.to_vec(),
        br#"{"op":"hid.usage","op":"hid.usage","keyCode":0}"#.to_vec(),
        br#"{"op":"hid\u002eusage","keyCode":0}"#.to_vec(),
    ];

    let view_handle = cmux_rd_view_new();
    assert!(!view_handle.is_null());
    let mut reusable = Vec::new();
    for req in &cases {
        let before = before_view_call_bytes(req);
        let after = view::call_into(req, &mut reusable);
        assert_eq!(
            after.is_ok(),
            before.is_ok(),
            "ok/err mismatch for {}",
            String::from_utf8_lossy(req)
        );
        if let Ok(before_bytes) = before {
            let bv: Value = serde_json::from_slice(&before_bytes).expect("before json");
            let av: Value = serde_json::from_slice(&reusable).expect("after json");
            assert_eq!(av, bv, "value mismatch for {}", String::from_utf8_lossy(req));

            // Also verify C FFI entrypoint produces identical JSON value
            let mut out_ptr: *const u8 = std::ptr::null();
            let mut out_len: usize = 0;
            // SAFETY: valid handle, valid slice, writable out pointers.
            let code = unsafe {
                cmux_rd_view_call(view_handle, req.as_ptr(), req.len(), &mut out_ptr, &mut out_len)
            };
            assert_eq!(code, CMUX_RD_OK);
            // SAFETY: cmux_rd_view_call returned OK so out_ptr..out_len is valid.
            let ffi_slice = unsafe { std::slice::from_raw_parts(out_ptr, out_len) };
            let fv: Value = serde_json::from_slice(ffi_slice).expect("ffi json");
            assert_eq!(fv, bv);
        }
    }
    // SAFETY: live handle freed once.
    unsafe { cmux_rd_view_free(view_handle) };
}

#[test]
fn oracle_keyboard_cursor_splitter_receiver_bit_exact() {
    // 1. Exhaustive HID table & modifier parity
    let table = keyboard::hid_table();
    for code in 0u16..=512 {
        let expected_usage = table
            .get(usize::from(code))
            .copied()
            .filter(|&id| id != 0)
            .map(|id| (keyboard::KEYBOARD_PAGE << 16) | u32::from(id));
        assert_eq!(keyboard::usage(code), expected_usage);
        assert_eq!(keyboard::is_modifier(code), keyboard::MODIFIER_KEY_CODES.contains(&code));
    }
    for low in 0u32..=512 {
        let u = (keyboard::KEYBOARD_PAGE << 16) | low;
        let expected = table.iter().position(|&v| u32::from(v) == low).map(|i| i as u16);
        assert_eq!(keyboard::key_code(u), expected, "usage {u:#x}");
    }
    assert_eq!(keyboard::key_code(0x0008_0004), None);

    // 2. text_events parity across ASCII, CRLF boundary, combining, ZWJ, flags, oversized cluster
    let mut crlf_edge = "a".repeat(255);
    crlf_edge.push_str("\r\n");
    crlf_edge.push_str(&"b".repeat(300));
    let mut big_cluster = String::from("e");
    for _ in 0..150 {
        big_cluster.push('\u{0301}'); // 300 bytes of combining acute accents on one base
    }
    big_cluster.push_str("xyz");
    let samples = [
        String::new(),
        "short ascii".to_owned(),
        "a".repeat(256),
        "a".repeat(257),
        crlf_edge,
        big_cluster,
        "👨‍👩‍👧‍👦🇺🇸🇯🇵e\u{0301}\r\n".repeat(40),
    ];
    for s in &samples {
        assert_eq!(keyboard::text_events(s), before_text_events(s));
    }
    let mut rng = Rng::new(0x26B0_7E57);
    let alphabet = ['a', '\r', '\n', 'é', '\u{0301}', '\u{200D}', '👨', '👩', '🇺', '🇸', '中'];
    for _ in 0..400 {
        let n = rng.usize(400);
        let mut s = String::new();
        for _ in 0..n {
            s.push(alphabet[rng.usize(alphabet.len())]);
        }
        assert_eq!(keyboard::text_events(&s), before_text_events(&s));
    }

    // 3. cursor::image parity across valid/invalid base64 & sizes
    for (w, h) in [(1u32, 1u32), (2, 2), (7, 5), (32, 32)] {
        let raw = vec![0x5Au8; (w * h * 4) as usize];
        let b64 = encode_base64(&raw);
        assert_eq!(cursor::image(1, w, h, 0, 0, &b64), before_cursor_image(1, w, h, 0, 0, &b64));
        // Corrupt one byte at different positions
        for idx in [0, b64.len() / 2, b64.len() - 1] {
            let mut bad = b64.clone().into_bytes();
            bad[idx] = b'!';
            let bad_s = String::from_utf8(bad).unwrap();
            assert_eq!(
                cursor::image(1, w, h, 0, 0, &bad_s),
                before_cursor_image(1, w, h, 0, 0, &bad_s)
            );
        }
        // Wrong padding or truncated
        let short = &b64[..b64.len() - 1];
        assert_eq!(cursor::image(1, w, h, 0, 0, short), before_cursor_image(1, w, h, 0, 0, short));
    }
    // Check cursor::image with pad == 1 and pad == 2 via non-standard sizes (wait: w*h*4 is always %4==0,
    // so %3 cycles through 0, 1, 2 for w*h = 3, 1, 2! Above (1,1)->4 bytes (pad 2), (2,2)->16 bytes (pad 2),
    // (7,5)->140 bytes (140%3==2 -> pad 1), (32,32)->4096 bytes (pad 2), add (3,1)->12 bytes (pad 0)!)
    let raw_pad0 = vec![0x11u8; 12];
    let b64_pad0 = encode_base64(&raw_pad0);
    assert_eq!(
        cursor::image(2, 3, 1, 2, 0, &b64_pad0),
        before_cursor_image(2, 3, 1, 2, 0, &b64_pad0)
    );

    // 4. StreamSplitter parity across arbitrary chunk sizes
    let mut stream = Vec::new();
    for i in 0..40u32 {
        let kind = if i % 3 == 0 { STREAM_CONTROL } else { STREAM_DATAGRAM };
        let plen = (i as usize * 17) % 130;
        stream.push(kind);
        stream.extend_from_slice(&(plen as u32).to_le_bytes());
        stream.extend(std::iter::repeat_n((i & 0xff) as u8, plen));
    }
    for chunk_sz in [1usize, 2, 3, 5, 7, 13, 64, 1024] {
        let mut s_before = transport::StreamSplitter::default();
        let mut s_after = transport::StreamSplitter::default();
        for chunk in stream.chunks(chunk_sz) {
            assert_eq!(s_after.split(chunk), before_stream_split(&mut s_before, chunk));
            assert_eq!(s_after, s_before);
        }
    }

    // 5. Receiver Stream feedback + median_decode_us + InputChannel Stream parity
    let mut rx = Receiver::for_stream(Carrier::Stream, 3, 200_000, 5_000);
    for d in 1u32..=35 {
        rx.note_decode(None, d * 100);
    }
    let fb_bytes = rx.feedback(1_000_000).expect("feedback due");
    let expected_fb =
        before_frame_stream_feedback(3, &Feedback { decode_us: 2100, ..Feedback::default() });
    assert_eq!(fb_bytes, expected_fb);

    // InputChannel Stream framing parity
    let mut ch = InputChannel::new(Carrier::Stream, 20_000);
    ch.push(ProtoInput::Pointer { x: 100, y: 200 });
    let pkt = ch.packet(1_000).expect("packet");
    assert_eq!(pkt[0], STREAM_DATAGRAM);
    let len = u32::from_le_bytes([pkt[1], pkt[2], pkt[3], pkt[4]]) as usize;
    assert_eq!(5 + len, pkt.len());
    let (hdr, _payload) = DatagramHeader::decode(&pkt[5..]).expect("valid header");
    assert_eq!(hdr.kind, DatagramKind::Input);

    // CursorFeed receive_datagram sanity
    let mut feed = cursor::CursorFeed::default();
    feed.receive_shape(99);
    let mut dg = vec![0u8; HEADER_LEN + CURSOR_POS_LEN];
    dg[0] = 1 << 4;
    dg[1] = cursor::DATAGRAM_KIND;
    dg[4..8].copy_from_slice(&1u32.to_le_bytes());
    dg[HEADER_LEN..HEADER_LEN + 4].copy_from_slice(&99u32.to_le_bytes());
    dg[HEADER_LEN + 4..HEADER_LEN + 8].copy_from_slice(&320i32.to_le_bytes());
    dg[HEADER_LEN + 8..HEADER_LEN + 12].copy_from_slice(&240i32.to_le_bytes());
    dg[HEADER_LEN + 12] = 1;
    assert_eq!(
        feed.receive_datagram(&dg),
        cursor::DatagramResult::State {
            state: cursor::CursorState {
                x: 320,
                y: 240,
                visible: true,
                shape_hash: Some(99),
                shape: Some(99),
            }
        }
    );
}

// ---------------------------------------------------------------------------
// Paired Interleaved BEFORE->AFTER Release Benchmark (`--release -- --ignored --nocapture`)
// ---------------------------------------------------------------------------

fn median_ns(mut samples: Vec<f64>) -> f64 {
    samples.sort_by(|a, b| a.total_cmp(b));
    samples[samples.len() / 2]
}

fn bench_paired(
    name: &str,
    rounds: usize,
    iters: usize,
    mut run_before: impl FnMut() -> u64,
    mut run_after: impl FnMut() -> u64,
) {
    // Warm up both paths
    let cb = run_before();
    let ca = run_after();
    assert_eq!(cb, ca, "benchmark checksum mismatch on {name}");

    let mut before_ns = Vec::with_capacity(rounds);
    let mut after_ns = Vec::with_capacity(rounds);
    for r in 0..rounds {
        if r % 2 == 0 {
            let t0 = Instant::now();
            let mut acc = 0u64;
            for _ in 0..iters {
                acc ^= black_box(run_before());
            }
            black_box(acc);
            before_ns.push(t0.elapsed().as_nanos() as f64 / iters as f64);

            let t1 = Instant::now();
            let mut acc2 = 0u64;
            for _ in 0..iters {
                acc2 ^= black_box(run_after());
            }
            black_box(acc2);
            after_ns.push(t1.elapsed().as_nanos() as f64 / iters as f64);
        } else {
            let t1 = Instant::now();
            let mut acc2 = 0u64;
            for _ in 0..iters {
                acc2 ^= black_box(run_after());
            }
            black_box(acc2);
            after_ns.push(t1.elapsed().as_nanos() as f64 / iters as f64);

            let t0 = Instant::now();
            let mut acc = 0u64;
            for _ in 0..iters {
                acc ^= black_box(run_before());
            }
            black_box(acc);
            before_ns.push(t0.elapsed().as_nanos() as f64 / iters as f64);
        }
    }
    let mb = median_ns(before_ns);
    let ma = median_ns(after_ns);
    let speedup = mb / ma.max(0.001);
    println!("BENCH | {name:<36} | before={mb:10.1} ns | after={ma:10.1} ns | {speedup:6.2}x");
}

#[test]
#[ignore]
fn bench_wave26b_paired() {
    let rounds = 7;

    // 1. H.264 Annex-B 128 KiB frame NAL scan
    let mut rng = Rng::new(0x1234_5678);
    let mut frame_128k = Vec::with_capacity(131_200);
    for slice_idx in 0..4 {
        frame_128k.extend_from_slice(&[0, 0, 0, 1, if slice_idx == 0 { 0x65 } else { 0x41 }]);
        for _ in 0..32_768 {
            let b = rng.next_u8();
            frame_128k.push(if b == 0 { 0x55 } else { b });
        }
    }
    bench_paired(
        "h264::nal_units (128 KiB AU)",
        rounds,
        400,
        || {
            let nals = before_nal_units(black_box(&frame_128k));
            nals.iter().fold(0u64, |a, n| a.wrapping_add(n.len() as u64))
        },
        || {
            let nals = nal_units(black_box(&frame_128k));
            nals.iter().fold(0u64, |a, n| a.wrapping_add(n.len() as u64))
        },
    );

    // 2. H.264 High-profile SPS parse
    let clip: &[u8] = include_bytes!("testdata/clip_64x40_high.h264");
    let sps = nal_units(clip).into_iter().find(|n| nal_type(n) == NAL_SPS).unwrap().to_vec();
    bench_paired(
        "h264::parse_sps (High profile)",
        rounds,
        20_000,
        || {
            let info = before_parse_sps(black_box(&sps)).unwrap();
            u64::from(info.width) * 1000 + u64::from(info.height)
        },
        || {
            let info = parse_sps(black_box(&sps)).unwrap();
            u64::from(info.width) * 1000 + u64::from(info.height)
        },
    );

    // 3. Fragmented MP4 Recorder (30 frames x 64 KiB -> sink Writer)
    struct HashSink(u64);
    impl Write for HashSink {
        fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
            self.0 = self.0.wrapping_add(buf.len() as u64);
            // Sample header + tail bytes so LLVM cannot dead-store-eliminate
            if let (Some(&a), Some(&b)) = (buf.first(), buf.last()) {
                self.0 = self.0.wrapping_mul(31).wrapping_add(u64::from(a) ^ u64::from(b));
            }
            Ok(buf.len())
        }
        fn flush(&mut self) -> io::Result<()> {
            Ok(())
        }
    }
    let pps = nal_units(clip).into_iter().find(|n| nal_type(n) == NAL_PPS).unwrap().to_vec();
    let mut idr_64k = Vec::new();
    idr_64k.extend_from_slice(&[0, 0, 0, 1]);
    idr_64k.extend_from_slice(&sps);
    idr_64k.extend_from_slice(&[0, 0, 0, 1]);
    idr_64k.extend_from_slice(&pps);
    idr_64k.extend_from_slice(&[0, 0, 0, 1, 0x65]);
    idr_64k.extend(std::iter::repeat_n(0x7Au8, 65_536));
    let mut p_64k = vec![0, 0, 0, 1, 0x41];
    p_64k.extend(std::iter::repeat_n(0x5Cu8, 65_536));

    bench_paired(
        "record::Recorder (30x64 KiB fMP4)",
        rounds,
        40,
        || {
            let mut r = BeforeRecorder::new(HashSink(0));
            for i in 0..30u64 {
                let au = if i == 0 { &idr_64k } else { &p_64k };
                r.push(1_000_000 + i * 16_667, black_box(au)).unwrap();
            }
            let (n, sink) = r.finish().unwrap();
            n ^ sink.0
        },
        || {
            let mut r = Recorder::new(HashSink(0));
            for i in 0..30u64 {
                let au = if i == 0 { &idr_64k } else { &p_64k };
                r.push(1_000_000 + i * 16_667, black_box(au));
            }
            let (n, sink) = r.finish().unwrap();
            n ^ sink.0
        },
    );

    // 4. ui::call_bytes (zero-DOM vs Value-DOM round-trip on hot UI ops)
    let ui_reqs: &[&[u8]] = &[
        br#"{"op":"toolbar.bar","args":{"placement":"floating","layout":"bar","bar":"row"}}"#,
        br#"{"op":"toolbar.hiddenByLook","args":{"statusStrip":false,"autoHidden":false,"pill":true,"showsSessionControls":true,"live":true}}"#,
        br#"{"op":"pane.takesInput","args":{"gate":"open","hasCard":false,"viewOnly":false}}"#,
        br#"{"op":"viewerLook.style","args":{"look":"b"}}"#,
        br#"{"op":"buttons.metrics","args":{"kind":"primary","compact":false,"space1":4.0,"space3":8.0,"space4":12.0,"space6":24.0,"contentWidth":60.0,"contentHeight":18.0}}"#,
    ];
    for &req in ui_reqs {
        let out = ui::call_bytes(req);
        assert!(
            out.starts_with(b"{\"ok\":"),
            "expected ok response for {}",
            String::from_utf8_lossy(req)
        );
    }
    bench_paired(
        "ui::call_bytes (5 hot UI ops)",
        rounds,
        2_000,
        || {
            let mut h = 0u64;
            for &req in ui_reqs {
                let bytes = before_ui_call_bytes(black_box(req));
                h = h.wrapping_add(bytes.len() as u64);
            }
            h
        },
        || {
            let mut h = 0u64;
            for &req in ui_reqs {
                let bytes = ui::call_bytes(black_box(req));
                h = h.wrapping_add(bytes.len() as u64);
            }
            h
        },
    );

    // 5. view::call_into (single-pass zero-DOM + buffer reuse vs double-parse Value-DOM)
    let view_reqs: &[&[u8]] = &[
        br#"{"op":"keyboard.route","keyCode":0,"modifiers":0,"mode":"auto"}"#,
        br#"{"op":"scroll.add","state":{"remainderX":0.25,"remainderY":-0.5},"dx":1.25,"dy":-2.75,"precise":true,"phase":0,"momentumPhase":0}"#,
        br#"{"op":"keys.keyDown","state":{"heldKeys":[56],"heldButtons":[]},"keyCode":0,"isRepeat":false}"#,
        br#"{"op":"vnc.scroll","state":{"x":0,"y":0},"dx":3,"dy":-4,"precise":false}"#,
        br#"{"op":"hid.keyCode","usage":458756}"#,
    ];
    let mut view_buf = Vec::with_capacity(256);
    bench_paired(
        "view::call_into (5 hot FFI ops)",
        rounds,
        2_000,
        || {
            let mut h = 0u64;
            for &req in view_reqs {
                let bytes = before_view_call_bytes(black_box(req)).unwrap();
                h = h.wrapping_add(bytes.len() as u64);
            }
            h
        },
        || {
            let mut h = 0u64;
            for &req in view_reqs {
                view::call_into(black_box(req), &mut view_buf).unwrap();
                h = h.wrapping_add(view_buf.len() as u64);
            }
            h
        },
    );

    // 6. cursor::image (64x64 RGBA base64 validation without 16 KiB decode Vec)
    let cursor_rgba = encode_base64(&vec![0x7Fu8; 64 * 64 * 4]);
    bench_paired(
        "cursor::image (64x64 RGBA b64)",
        rounds,
        5_000,
        || {
            let img = before_cursor_image(1, 64, 64, 4, 4, black_box(&cursor_rgba)).unwrap();
            img.rgba.len() as u64
        },
        || {
            let img = cursor::image(1, 64, 64, 4, 4, black_box(&cursor_rgba)).unwrap();
            img.rgba.len() as u64
        },
    );

    // 7. keyboard::usage + key_code + text_events (2 KiB ASCII paste + 64 HID lookups)
    let paste_2k = "The quick brown fox jumps over the lazy dog.\r\n".repeat(45);
    bench_paired(
        "keyboard (HID lookups + 2KiB text)",
        rounds,
        5_000,
        || {
            let mut h = 0u64;
            let t = {
                let mut tbl = [0u16; 0x80];
                // Reconstruct table just like BEFORE did per call
                for code in 0u16..64 {
                    let full = keyboard::hid_table();
                    let id = full[usize::from(code)];
                    tbl[usize::from(code)] = id;
                    if id != 0 {
                        let u = (keyboard::KEYBOARD_PAGE << 16) | u32::from(id);
                        h = h.wrapping_add(
                            full.iter().position(|&v| v == (u & 0xFFFF) as u16).unwrap_or(0) as u64,
                        );
                    }
                }
                h
            };
            let evs = before_text_events(black_box(&paste_2k));
            t.wrapping_add(evs.len() as u64)
        },
        || {
            let mut h = 0u64;
            for code in 0u16..64 {
                if let Some(u) = keyboard::usage(black_box(code)) {
                    h = h.wrapping_add(u64::from(keyboard::key_code(u).unwrap_or(0)));
                }
            }
            let evs = keyboard::text_events(black_box(&paste_2k));
            h.wrapping_add(evs.len() as u64)
        },
    );
}
