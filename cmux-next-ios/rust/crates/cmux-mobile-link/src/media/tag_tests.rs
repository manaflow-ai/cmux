use super::*;
use crate::media::h264;
use crate::media::h264::tests::access_unit;

#[test]
fn a_tag_rides_the_access_unit_and_comes_off_whole() {
    let au = access_unit(true, 3000, 7);
    for tag in [0, 1, 0xdead_beef, u32::MAX] {
        let tagged = append(&au, tag);
        // A NAL unit of its own, after the slices; no zero bytes inside.
        assert_eq!(h264::nal_types(&tagged).last(), Some(&NAL_SEI));
        assert!(!tagged[au.len() + 4..].contains(&0));
        assert_eq!(peek(&tagged), Some(tag));
        let mut back = tagged.to_vec();
        assert_eq!(strip(&mut back), Some(tag));
        assert_eq!(back, au.to_vec());
    }
    let mut plain = au.to_vec();
    assert_eq!(strip(&mut plain), None);
    assert_eq!(plain, au.to_vec());
}

/// Through the packetizer and back: the receiver's frame ends with it,
/// and a keyframe still starts with its parameter sets.
#[test]
fn a_tagged_keyframe_still_starts_with_its_parameter_sets() {
    let au = access_unit(true, 5000, 9);
    let tagged = append(&au, 42);
    let mut packetizer = h264::Packetizer::default();
    let payloads = packetizer.payloads(&tagged, 1100);
    let first = payloads[0][0] & 0x1f;
    assert!(first == 24 || first == 7, "first packet NAL type {first}");
    let mut back = h264::depacketize(payloads.iter()).unwrap();
    assert!(h264::is_keyframe(&back));
    assert_eq!(strip(&mut back), Some(42));
}
