use super::*;
use std::sync::mpsc::channel;
use std::time::Duration;

#[test]
fn the_writer_thread_starts_with_the_first_answer() {
    let (written, received) = channel::<(Vec<u8>, Option<String>)>();
    let replies = PtyReplies::start(move |bytes| {
        let name = thread::current().name().map(str::to_owned);
        let _ = written.send((bytes.to_vec(), name));
    });
    assert!(matches!(*replies.writer.lock().recover_poison(), Writer::Idle(_)));

    // An empty answer is nothing to write and starts nothing.
    assert!(replies.send(Vec::new(), |_| panic!("an empty answer was written inline")));
    assert!(matches!(*replies.writer.lock().recover_poison(), Writer::Idle(_)));

    for answer in [b"one".to_vec(), b"two".to_vec()] {
        assert!(replies.send(answer, |_| panic!("the answer was written inline")));
    }
    assert!(matches!(*replies.writer.lock().recover_poison(), Writer::Running(_)));
    for expected in [b"one".to_vec(), b"two".to_vec()] {
        let (bytes, name) = received.recv_timeout(Duration::from_secs(10)).unwrap();
        assert_eq!(bytes, expected);
        assert_eq!(name.as_deref(), Some("terminal-host-replies"));
    }
}

#[test]
fn an_idle_writer_thread_ends_and_the_next_answer_restarts_it() {
    let (written, received) = channel::<Vec<u8>>();
    let replies = PtyReplies::start_with_idle(
        move |bytes| {
            let _ = written.send(bytes.to_vec());
        },
        Duration::from_millis(20),
    );
    assert!(replies.send(b"one".to_vec(), |_| panic!("written inline")));
    assert_eq!(received.recv_timeout(Duration::from_secs(10)).unwrap(), b"one");
    let deadline = std::time::Instant::now() + Duration::from_secs(10);
    while !matches!(*replies.writer.lock().recover_poison(), Writer::Idle(_)) {
        assert!(std::time::Instant::now() < deadline, "the idle writer never retired");
        thread::sleep(Duration::from_millis(5));
    }
    for answer in [b"two".to_vec(), b"three".to_vec()] {
        assert!(replies.send(answer, |_| panic!("written inline")));
    }
    assert_eq!(received.recv_timeout(Duration::from_secs(10)).unwrap(), b"two");
    assert_eq!(received.recv_timeout(Duration::from_secs(10)).unwrap(), b"three");
    assert_eq!(replies.queued.load(Ordering::Acquire), 0);
}
