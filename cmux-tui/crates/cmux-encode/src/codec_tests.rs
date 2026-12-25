use super::*;

#[test]
fn h264_idr_and_p() {
    let idr = [0, 0, 0, 1, 0x67, 1, 2, 0, 0, 1, 0x68, 3, 0, 0, 0, 1, 0x65, 0x88];
    let p = [0, 0, 0, 1, 0x41, 0x9a, 0x22];
    assert!(Codec::H264.is_keyframe(&idr));
    assert!(!Codec::H264.is_keyframe(&p));
    let nals: Vec<&[u8]> = annexb_nals(&idr).collect();
    assert_eq!(nals, vec![&[0x67, 1, 2][..], &[0x68, 3][..], &[0x65, 0x88][..]]);
}

#[test]
fn vp9_frame_type() {
    // frame_marker 10, profile 0, show_existing 0, frame_type 0 (key), show_frame 1.
    assert!(Codec::Vp9.is_keyframe(&[0b1000_0010]));
    // frame_type 1 (inter).
    assert!(!Codec::Vp9.is_keyframe(&[0b1000_0110]));
    // Not a VP9 frame marker.
    assert!(!Codec::Vp9.is_keyframe(&[0b0100_0010]));
}

#[test]
fn av1_key_and_inter() {
    // Temporal delimiter, sequence header (2 bytes), frame OBU whose header byte has
    // show_existing_frame 0 and frame_type 0.
    let key = [0x12, 0x00, 0x0a, 0x02, 0xaa, 0xbb, 0x32, 0x02, 0x10, 0x00];
    // Temporal delimiter, frame OBU with frame_type 1 (inter).
    let inter = [0x12, 0x00, 0x32, 0x02, 0x30, 0x00];
    assert!(Codec::Av1.is_keyframe(&key));
    assert!(!Codec::Av1.is_keyframe(&inter));
    assert_eq!(av1_obus(&key).map(|(t, _)| t).collect::<Vec<_>>(), vec![2, 1, 6]);
}

#[test]
fn names_round_trip() {
    for c in Codec::ALL {
        assert_eq!(Codec::parse(c.wire_name()), Some(c));
    }
}

/// Original Vec-based reference oracle for `annexb_nals`.
fn annexb_nals_oracle(au: &[u8]) -> Vec<&[u8]> {
    let mut starts = Vec::new();
    let mut skip_to = 0;
    for (i, w) in au.windows(3).enumerate() {
        if i >= skip_to && w == [0, 0, 1] {
            starts.push(i + 3);
            skip_to = i + 3;
        }
    }
    let ends: Vec<usize> = starts
        .iter()
        .skip(1)
        .map(|&s| {
            let e = s.saturating_sub(3);
            if e > 0 && au.get(e - 1) == Some(&0) { e - 1 } else { e }
        })
        .chain(std::iter::once(au.len()))
        .collect();
    starts.into_iter().zip(ends).filter_map(|(s, e)| au.get(s..e.max(s))).collect()
}

#[test]
fn annexb_nals_and_idr_match_oracle_on_edge_cases_and_swar_alignments() {
    let edge_cases: &[&[u8]] = &[
        &[],
        &[0],
        &[0, 0],
        &[0, 0, 0],
        &[0, 0, 1],
        &[0, 0, 0, 1],
        &[0, 0, 1, 0, 0, 1],
        &[0, 0, 1, 0, 0, 0, 1],
        &[0, 0, 1, 0, 0, 0, 0, 1],
        &[0, 0, 0, 1, 0, 0, 0, 1, 0x65],
        &[1, 0, 0, 1, 0x65, 1, 0, 0, 0, 1, 0x41],
        &[0x01, 0x00, 0x00, 0x00, 0x01, 0x65, 0x01, 0x00, 0x01],
        &[0, 0, 1, 0x67, 0, 0, 3, 1, 0, 0, 1, 0x65, 0, 0],
    ];
    for &au in edge_cases {
        let got: Vec<&[u8]> = annexb_nals(au).collect();
        let want = annexb_nals_oracle(au);
        assert_eq!(got, want, "annexb_nals mismatch on {au:?}");
        assert_eq!(
            Codec::H264.is_keyframe(au),
            want.iter().any(|n| n.first().is_some_and(|b| b & 0x1f == 5)),
            "is_keyframe mismatch on {au:?}"
        );
    }

    // Place start codes across every byte offset 0..=80 (covering 8-byte and 32-byte SWAR boundaries,
    // plus adjacent 0x01/0x00 bytes that trigger SWAR borrow bits).
    for offset in 0..=80 {
        for pad in [0x00u8, 0x01, 0xfe] {
            let mut au = vec![pad; offset];
            au.extend_from_slice(&[0, 0, 1, 0x67, 0x42, 0x01, 0x00]);
            au.extend_from_slice(&vec![pad; offset % 17]);
            au.extend_from_slice(&[0, 0, 0, 1, 0x65, 0x88, 0x00, 0x01]);
            au.extend_from_slice(&[pad; 35]);
            let got: Vec<&[u8]> = annexb_nals(&au).collect();
            let want = annexb_nals_oracle(&au);
            assert_eq!(got, want, "alignment mismatch offset={offset} pad={pad:#x}");
            assert_eq!(
                Codec::H264.is_keyframe(&au),
                want.iter().any(|n| n.first().is_some_and(|b| b & 0x1f == 5)),
            );
        }
    }
}
