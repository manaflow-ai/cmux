use std::sync::Arc;
use std::time::Duration;

use super::*;

#[tokio::test]
async fn signals_go_out_in_order_then_the_queue_closes() {
    let queue = Arc::new(SendQueue::default());
    let (sent_tx, mut sent) = tokio::sync::mpsc::unbounded_channel::<Message>();
    let sink = Box::pin(futures_util::sink::unfold(sent_tx, |sent, message: Message| async move {
        sent.send(message).map_err(|_| ())?;
        Ok::<_, ()>(sent)
    }));
    queue.push_signal(Signal::Text("offer".into())).unwrap();
    queue.push_signal(Signal::Ping).unwrap();
    queue.push_signal(Signal::Text("bye".into())).unwrap();
    queue.close();
    tokio::time::timeout(Duration::from_secs(5), queue.write_out(sink)).await.unwrap();
    let mut order = Vec::new();
    while let Ok(message) = sent.try_recv() {
        order.push(message);
    }
    assert_eq!(
        order,
        vec![Message::Text("offer".into()), Message::Ping(Vec::new().into()), Message::Text("bye".into())]
    );
    assert!(queue.push_signal(Signal::Ping).is_err());
}

#[test]
fn keepalives_go_ahead_of_queued_signals_in_their_own_order() {
    let queue = SendQueue::default();
    queue.push_signal(Signal::Text("offer".into())).unwrap();
    queue.push_signal(Signal::Text("ice".into())).unwrap();
    queue.push_keepalive(Signal::Ping).unwrap();
    queue.push_keepalive(Signal::Text("ping".into())).unwrap();
    let mut order = Vec::new();
    while let Some(Some(message)) = queue.pop() {
        order.push(message);
    }
    assert_eq!(
        order,
        vec![
            Message::Ping(Vec::new().into()),
            Message::Text("ping".into()),
            Message::Text("offer".into()),
            Message::Text("ice".into())
        ]
    );
}
