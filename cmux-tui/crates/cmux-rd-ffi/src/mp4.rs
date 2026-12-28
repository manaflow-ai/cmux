//! Hand-written fragmented MP4 (ISO/IEC 14496-12) boxes for one H.264 video
//! track: an init segment (`ftyp` + `moov` with `avcC` and `mvex`) and one
//! `moof` + `mdat` fragment per frame. Every fragment is self-contained, so
//! a file cut off after any fragment still plays up to it.

use crate::h264::SpsInfo;

/// Media time units per second: the host's capture clock is in microseconds.
pub const TIMESCALE: u32 = 1_000_000;
const TRACK_ID: u32 = 1;
/// Sample flags (14496-12 8.8.3.1): a sync sample depends on nothing; any
/// other sample depends on others and is not a sync sample.
const SYNC_FLAGS: u32 = 0x0200_0000;
const NON_SYNC_FLAGS: u32 = 0x0101_0000;
const MATRIX: [u32; 9] = [0x0001_0000, 0, 0, 0, 0x0001_0000, 0, 0, 0, 0x4000_0000];

/// Exact byte length of a single-sample `moof` (100 B) + `mdat` header (8 B).
pub(crate) const FRAGMENT_HEADER_LEN: usize = 108;

/// Pre-built template of the fixed 108-byte `moof` + `mdat` header.
/// Variable fields stamped per frame:
/// - `20..24`: `mfhd.sequence_number` (`seq: u32`)
/// - `60..68`: `tfdt.baseMediaDecodeTime` (`dts: u64`)
/// - `88..92`: `trun.sample_duration` (`duration: u32`)
/// - `92..96`: `trun.sample_size` (`sample_len: u32`)
/// - `96..100`: `trun.sample_flags` (`SYNC_FLAGS` or `NON_SYNC_FLAGS`)
/// - `100..104`: `mdat.size` (`8 + sample_len`)
#[rustfmt::skip]
const FRAGMENT_TEMPLATE: [u8; FRAGMENT_HEADER_LEN] = [
    // moof (size = 100)
    0, 0, 0, 100, b'm', b'o', b'o', b'f',
    // mfhd (size = 16, v0 flags = 0, seq = 0)
    0, 0, 0, 16, b'm', b'f', b'h', b'd', 0, 0, 0, 0, 0, 0, 0, 0,
    // traf (size = 76)
    0, 0, 0, 76, b't', b'r', b'a', b'f',
    // tfhd (size = 16, v0 flags = 0x02_0000 default-base-is-moof, track_id = 1)
    0, 0, 0, 16, b't', b'f', b'h', b'd', 0, 0x02, 0, 0, 0, 0, 0, 1,
    // tfdt (size = 20, v1 flags = 0, dts = 0u64)
    0, 0, 0, 20, b't', b'f', b'd', b't', 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    // trun (size = 32, v0 flags = 0x0701, sample_count = 1, data_offset = 108,
    //       duration = 0, size = 0, flags = 0)
    0, 0, 0, 32, b't', b'r', b'u', b'n', 0, 0, 0x07, 0x01,
    0, 0, 0, 1, 0, 0, 0, 108, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    // mdat header (size = 8, kind = "mdat")
    0, 0, 0, 8, b'm', b'd', b'a', b't',
];

/// Writes a box of `kind` whose body `body` appends, patching its size.
fn bx(out: &mut Vec<u8>, kind: &[u8; 4], body: impl FnOnce(&mut Vec<u8>)) {
    let start = out.len();
    out.extend_from_slice(&[0; 4]);
    out.extend_from_slice(kind);
    body(out);
    let size = u32::try_from(out.len().saturating_sub(start)).unwrap_or(u32::MAX);
    if let Some(slot) = out.get_mut(start..start + 4) {
        slot.copy_from_slice(&size.to_be_bytes());
    }
}

/// A full box: version and flags before the body.
fn full(
    out: &mut Vec<u8>,
    kind: &[u8; 4],
    version: u8,
    flags: u32,
    body: impl FnOnce(&mut Vec<u8>),
) {
    bx(out, kind, |o| {
        o.extend_from_slice(&((u32::from(version) << 24) | (flags & 0x00ff_ffff)).to_be_bytes());
        body(o);
    });
}

fn u16be(o: &mut Vec<u8>, v: u16) {
    o.extend_from_slice(&v.to_be_bytes());
}

fn u32be(o: &mut Vec<u8>, v: u32) {
    o.extend_from_slice(&v.to_be_bytes());
}

fn matrix(o: &mut Vec<u8>) {
    for v in MATRIX {
        u32be(o, v);
    }
}

/// `ftyp` and `moov` for a track whose first keyframe carried `sps` and
/// `pps` (NAL units, header bytes included).
pub fn init_segment(info: &SpsInfo, sps: &[u8], pps: &[u8]) -> Vec<u8> {
    let (w, h) = (clamp16(info.width), clamp16(info.height));
    let mut out = Vec::with_capacity(768 + sps.len() + pps.len());
    bx(&mut out, b"ftyp", |o| {
        o.extend_from_slice(b"isom");
        u32be(o, 0x200);
        o.extend_from_slice(b"isomiso6avc1mp41");
    });
    bx(&mut out, b"moov", |o| {
        full(o, b"mvhd", 0, 0, |o| {
            o.extend_from_slice(&[0; 8]); // creation, modification
            u32be(o, 1000);
            u32be(o, 0); // duration: fragments carry it
            u32be(o, 0x0001_0000); // rate 1.0
            u16be(o, 0x0100); // volume 1.0
            o.extend_from_slice(&[0; 10]);
            matrix(o);
            o.extend_from_slice(&[0; 24]); // pre_defined
            u32be(o, TRACK_ID + 1);
        });
        bx(o, b"trak", |o| {
            full(o, b"tkhd", 0, 0x3, |o| {
                o.extend_from_slice(&[0; 8]);
                u32be(o, TRACK_ID);
                o.extend_from_slice(&[0; 4 + 4 + 8]); // reserved, duration, reserved
                o.extend_from_slice(&[0; 8]); // layer, group, volume, reserved
                matrix(o);
                u32be(o, u32::from(w) << 16);
                u32be(o, u32::from(h) << 16);
            });
            bx(o, b"mdia", |o| {
                full(o, b"mdhd", 0, 0, |o| {
                    o.extend_from_slice(&[0; 8]);
                    u32be(o, TIMESCALE);
                    u32be(o, 0);
                    u16be(o, 0x55c4); // "und"
                    u16be(o, 0);
                });
                full(o, b"hdlr", 0, 0, |o| {
                    u32be(o, 0);
                    o.extend_from_slice(b"vide");
                    o.extend_from_slice(&[0; 12]);
                    o.extend_from_slice(b"cmux screen\0");
                });
                bx(o, b"minf", |o| {
                    full(o, b"vmhd", 0, 1, |o| o.extend_from_slice(&[0; 8]));
                    bx(o, b"dinf", |o| {
                        full(o, b"dref", 0, 0, |o| {
                            u32be(o, 1);
                            full(o, b"url ", 0, 1, |_| {});
                        });
                    });
                    bx(o, b"stbl", |o| {
                        full(o, b"stsd", 0, 0, |o| {
                            u32be(o, 1);
                            avc1(o, info, w, h, sps, pps);
                        });
                        full(o, b"stts", 0, 0, |o| u32be(o, 0));
                        full(o, b"stsc", 0, 0, |o| u32be(o, 0));
                        full(o, b"stsz", 0, 0, |o| o.extend_from_slice(&[0; 8]));
                        full(o, b"stco", 0, 0, |o| u32be(o, 0));
                    });
                });
            });
        });
        bx(o, b"mvex", |o| {
            full(o, b"trex", 0, 0, |o| {
                u32be(o, TRACK_ID);
                u32be(o, 1); // sample description index
                o.extend_from_slice(&[0; 12]); // default duration, size, flags
            });
        });
    });
    out
}

fn clamp16(v: u32) -> u16 {
    u16::try_from(v).unwrap_or(u16::MAX)
}

/// The `avc1` sample entry and its `avcC` (14496-15 5.3.3.1).
fn avc1(o: &mut Vec<u8>, info: &SpsInfo, w: u16, h: u16, sps: &[u8], pps: &[u8]) {
    bx(o, b"avc1", |o| {
        o.extend_from_slice(&[0; 6]);
        u16be(o, 1); // data reference index
        o.extend_from_slice(&[0; 16]); // pre_defined, reserved
        u16be(o, w);
        u16be(o, h);
        u32be(o, 0x0048_0000); // 72 dpi
        u32be(o, 0x0048_0000);
        u32be(o, 0);
        u16be(o, 1); // frame count
        o.extend_from_slice(&[0; 32]); // compressor name
        u16be(o, 0x0018);
        u16be(o, 0xffff);
        bx(o, b"avcC", |o| {
            o.extend_from_slice(&[
                1,
                info.profile_idc,
                info.constraint_flags,
                info.level_idc,
                0xff,
                0xe1,
            ]);
            u16be(o, clamp16(sps.len() as u32));
            o.extend_from_slice(sps);
            o.push(1);
            u16be(o, clamp16(pps.len() as u32));
            o.extend_from_slice(pps);
            if SpsInfo::high_profile(info.profile_idc) {
                let depth = |d: u32| 0xf8 | (d.saturating_sub(8) & 0x7) as u8;
                o.push(0xfc | (info.chroma_format_idc & 0x3) as u8);
                o.push(depth(info.bit_depth_luma));
                o.push(depth(info.bit_depth_chroma));
                o.push(0); // no SPS extensions
            }
        });
    });
}

/// Stamps the 108-byte `moof` + `mdat` header for one sample directly into
/// `dst`, avoiding dynamic box-size backpatching and intermediate allocations.
#[inline]
pub(crate) fn write_fragment_header(
    dst: &mut [u8; FRAGMENT_HEADER_LEN],
    seq: u32,
    dts: u64,
    duration: u32,
    sample_len: usize,
    sync: bool,
) {
    *dst = FRAGMENT_TEMPLATE;
    let sample_size = u32::try_from(sample_len).unwrap_or(u32::MAX);
    let mdat_size = u32::try_from(sample_len.saturating_add(8)).unwrap_or(u32::MAX);
    let sample_flags = if sync { SYNC_FLAGS } else { NON_SYNC_FLAGS };
    if let Some(s) = dst.get_mut(20..24) {
        s.copy_from_slice(&seq.to_be_bytes());
    }
    if let Some(s) = dst.get_mut(60..68) {
        s.copy_from_slice(&dts.to_be_bytes());
    }
    if let Some(s) = dst.get_mut(88..92) {
        s.copy_from_slice(&duration.to_be_bytes());
    }
    if let Some(s) = dst.get_mut(92..96) {
        s.copy_from_slice(&sample_size.to_be_bytes());
    }
    if let Some(s) = dst.get_mut(96..100) {
        s.copy_from_slice(&sample_flags.to_be_bytes());
    }
    if let Some(s) = dst.get_mut(100..104) {
        s.copy_from_slice(&mdat_size.to_be_bytes());
    }
}

/// One fragment holding one sample: `moof` (sequence `seq`, decode time
/// `dts`) and the `mdat` with `sample` (length-prefixed NAL units).
#[cfg(test)]
pub fn fragment(seq: u32, dts: u64, duration: u32, sample: &[u8], sync: bool) -> Vec<u8> {
    let mut header = [0u8; FRAGMENT_HEADER_LEN];
    write_fragment_header(&mut header, seq, dts, duration, sample.len(), sync);
    let mut out = Vec::with_capacity(FRAGMENT_HEADER_LEN + sample.len());
    out.extend_from_slice(&header);
    out.extend_from_slice(sample);
    out
}
