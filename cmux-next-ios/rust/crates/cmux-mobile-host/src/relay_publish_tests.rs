use super::*;

#[test]
fn the_coalescer_batches_by_window_and_size() {
    let start = Instant::now();
    let mut c = Coalescer::new(Duration::from_millis(250));
    assert!(c.push(b"a", start).is_none());
    assert!(c.push(b"bb", start + Duration::from_millis(100)).is_none());
    let batch = c.push(b"ccc", start + Duration::from_millis(260)).unwrap();
    assert_eq!(Coalescer::split(&batch).unwrap(), [&b"a"[..], b"bb", b"ccc"]);
    assert!(c.take().is_none());
    let big = vec![7u8; MAX_PLAINTEXT / 2];
    assert!(c.push(&big, start).is_none());
    let first = c.push(&big, start).unwrap();
    assert_eq!(Coalescer::split(&first).unwrap().len(), 1, "the second would not fit");
    assert_eq!(Coalescer::split(&c.take().unwrap()).unwrap().len(), 1);
}

#[test]
fn a_batch_that_is_not_framed_does_not_split() {
    assert!(Coalescer::split(&[0, 0, 0, 9, 1]).is_none());
}
