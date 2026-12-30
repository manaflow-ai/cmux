//! In-place AVCC-to-Annex-B conversion and vectorizable NV12 chroma interleaving for VideoToolbox.

/// Converts 4-byte length-prefixed AVCC NAL units in `buf` to 4-byte Annex-B start codes
/// (`[0, 0, 0, 1]`) in place, returning the number of valid bytes converted. Any truncated
/// trailing NAL stops the loop so the caller can truncate the buffer cleanly.
pub(super) fn avcc_to_annexb_in_place(buf: &mut [u8]) -> usize {
    let total = buf.len();
    let mut at = 0usize;
    while let Some(hdr) = buf.get_mut(at..at.saturating_add(4)) {
        let len = u32::from_be_bytes(<[u8; 4]>::try_from(&*hdr).unwrap_or([0; 4])) as usize;
        let Some(next) = at.checked_add(4).and_then(|start| start.checked_add(len)) else {
            break;
        };
        if next > total {
            break;
        }
        hdr.copy_from_slice(&[0, 0, 0, 1]);
        at = next;
    }
    at
}

/// Interleaves planar I420 `u_row` and `v_row` into packed NV12 `[u0, v0, u1, v1, ...]` pairs
/// without per-pixel bounds checks so LLVM can vectorize the row copy.
pub(super) fn interleave_chroma_row(u_row: &[u8], v_row: &[u8], dst_uv: &mut [u8]) {
    let (pairs, _) = dst_uv.as_chunks_mut::<2>();
    for (pair, (&u_px, &v_px)) in pairs.iter_mut().zip(u_row.iter().zip(v_row)) {
        *pair = [u_px, v_px];
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn avcc_to_annexb_in_place_converts_valid_nals_and_stops_at_truncated_tail() {
        let mut buf = vec![
            0, 0, 0, 2, 0x65, 0x88, // NAL 1 (2 bytes)
            0, 0, 0, 3, 0x41, 0x9a, 0x01, // NAL 2 (3 bytes)
        ];
        let valid = avcc_to_annexb_in_place(&mut buf);
        assert_eq!(valid, buf.len());
        assert_eq!(buf, vec![0, 0, 0, 1, 0x65, 0x88, 0, 0, 0, 1, 0x41, 0x9a, 0x01]);

        // Truncated trailing NAL: stops before the incomplete NAL.
        let mut truncated = vec![0, 0, 0, 2, 0xaa, 0xbb, 0, 0, 0, 99, 0xcc];
        let valid = avcc_to_annexb_in_place(&mut truncated);
        truncated.truncate(valid);
        assert_eq!(truncated, vec![0, 0, 0, 1, 0xaa, 0xbb]);

        // Trailing < 4 bytes: stops cleanly.
        let mut short = vec![0, 0, 0, 1, 0x42, 0xff, 0xee];
        let valid = avcc_to_annexb_in_place(&mut short);
        short.truncate(valid);
        assert_eq!(short, vec![0, 0, 0, 1, 0x42]);
    }

    #[test]
    fn interleave_chroma_row_packs_uv_pairs_in_order() {
        let u = [10, 20, 30, 40, 50];
        let v = [11, 21, 31, 41, 51];
        let mut dst = [0u8; 10];
        interleave_chroma_row(&u, &v, &mut dst);
        assert_eq!(dst, [10, 11, 20, 21, 30, 31, 40, 41, 50, 51]);
    }
}
