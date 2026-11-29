use std::sync::Arc;

use super::*;

fn item(byte: u8, len: usize) -> Queued {
    Queued { datagram: Bytes::from(vec![byte; len]), to: "203.0.113.9:4000".parse().unwrap() }
}

/// A stream allocation backs up behind a video burst: the handshake and
/// the keystroke queued after it still leave first.
#[tokio::test]
async fn control_and_input_never_wait_behind_bulk() {
    let queue = Arc::new(ClassQueue::default());
    let permits = Arc::new(tokio::sync::Semaphore::new(0));
    let (sent_tx, mut sent) = tokio::sync::mpsc::unbounded_channel();
    let writer = tokio::spawn({
        let (queue, permits) = (Arc::clone(&queue), Arc::clone(&permits));
        async move {
            while let Some(item) = queue.next().await {
                let Ok(permit) = permits.acquire().await else { return };
                permit.forget();
                let _ = sent_tx.send(item);
            }
        }
    });
    for _ in 0..2000 {
        queue.push(item(0xB0, 1200), SendClass::Bulk);
    }
    queue.push(item(0x1E, 120), SendClass::Input);
    queue.push(item(0x01, 148), SendClass::Control);
    permits.add_permits(4);
    let mut order = Vec::new();
    for _ in 0..4 {
        let got = tokio::time::timeout(Duration::from_secs(5), sent.recv()).await.unwrap().unwrap();
        order.push(got.datagram[0]);
    }
    // The writer may already hold one bulk datagram.
    let position = |byte: u8| order.iter().position(|b| *b == byte).expect("sent");
    assert!(position(0x01) <= 1 && position(0x1E) <= 2, "sent in this order: {order:x?}");
    assert!(position(0x01) < position(0x1E), "{order:x?}");
    queue.close();
    permits.close();
    writer.await.unwrap();
}

#[test]
fn classes_are_bounded_and_drop_their_oldest() {
    let queue = ClassQueue::default();
    for index in 0..2000u32 {
        let mut datagram = vec![0u8; 1200];
        datagram[..4].copy_from_slice(&index.to_be_bytes());
        queue.push(Queued { datagram: datagram.into(), to: item(0, 0).to }, SendClass::Bulk);
    }
    for _ in 0..10 {
        queue.push(item(1, 120), SendClass::Input);
    }
    assert!(queue.queued_bytes(SendClass::Bulk) <= BULK_BYTES);
    assert!(queue.dropped(SendClass::Bulk) > 1500, "{}", queue.dropped(SendClass::Bulk));
    // Bulk never pushes out input.
    assert_eq!(queue.dropped(SendClass::Input), 0);
    assert_eq!(queue.queued_bytes(SendClass::Input), 1200);
    // The newest bulk datagrams are the ones kept.
    let mut last = None;
    while let Some(got) = queue.lock().pop() {
        if got.datagram.len() == 1200 {
            last = Some(u32::from_be_bytes(got.datagram[..4].try_into().unwrap()));
        }
    }
    assert_eq!(last, Some(1999));
}

#[test]
fn bulk_and_media_share_the_stream_by_bytes() {
    let queue = ClassQueue::default();
    for _ in 0..100 {
        queue.push(item(0xB0, 1200), SendClass::Bulk);
        queue.push(item(0x3D, 600), SendClass::Media);
    }
    let (mut bulk, mut media) = (0usize, 0usize);
    for _ in 0..60 {
        let got = queue.lock().pop().expect("queued");
        match got.datagram[0] {
            0xB0 => bulk += got.datagram.len(),
            0x3D => media += got.datagram.len(),
            other => panic!("unexpected {other:x}"),
        }
    }
    assert!(bulk.abs_diff(media) <= 1200, "bulk {bulk} bytes, media {media} bytes");
    for _ in 0..1000 {
        queue.push(item(0x3D, 1200), SendClass::Media);
    }
    assert!(queue.queued_bytes(SendClass::Media) <= MEDIA_BYTES);
    assert!(queue.dropped(SendClass::Media) > 0);
}

#[tokio::test(start_paused = true)]
async fn stale_media_is_dropped() {
    let queue = ClassQueue::default();
    queue.push(item(0x3D, 600), SendClass::Media);
    tokio::time::advance(MEDIA_MAX_AGE + Duration::from_millis(1)).await;
    queue.push(item(0x3E, 600), SendClass::Media);
    assert_eq!(queue.lock().pop(), Some(item(0x3E, 600)));
    assert_eq!(queue.dropped(SendClass::Media), 1);
    assert_eq!(queue.lock().pop(), None);
}

#[tokio::test]
async fn a_closed_queue_refuses_and_ends_the_writer() {
    let queue = Arc::new(ClassQueue::default());
    assert!(queue.push(item(0, 1200), SendClass::Bulk));
    let waiting = tokio::spawn({
        let queue = Arc::clone(&queue);
        async move {
            let _ = queue.next().await;
            queue.next().await
        }
    });
    tokio::task::yield_now().await;
    queue.close();
    assert!(tokio::time::timeout(Duration::from_secs(5), waiting).await.unwrap().unwrap().is_none());
    assert!(!queue.push(item(0, 10), SendClass::Control));
    assert_eq!(queue.queued_bytes(SendClass::Bulk), 0);
}

#[test]
fn classes_follow_the_datagram_shape() {
    let data = |len: usize| {
        let mut datagram = vec![0u8; len];
        datagram[0] = 4;
        datagram
    };
    let mut initiation = vec![0u8; 148];
    initiation[0] = 1;
    assert_eq!(send_class(&initiation), SendClass::Control);
    assert_eq!(send_class(&data(32)), SendClass::Control, "keepalive");
    assert_eq!(send_class(&data(32 + 64)), SendClass::Input, "a TCP ACK");
    assert_eq!(send_class(&data(INPUT_MAX)), SendClass::Input);
    assert_eq!(send_class(&data(INPUT_MAX + 16)), SendClass::Bulk);
    assert_eq!(send_class(&data(1312)), SendClass::Bulk, "a full-size segment or RTP packet");
}
