//! Carrying a circuit's bytes to and from what it reached on this machine.

use super::*;

/// Carry bytes between `io` and the Noise link until either side ends, then close both.
pub(super) async fn pump<S>(link: Box<dyn FrameLink>, io: S, stats: &Stats)
where
    S: AsyncRead + AsyncWrite + Send + Unpin,
{
    pump_until(link, io, stats, std::future::pending()).await;
}

/// [`pump`], ended by `stop` too: both sides are closed as soon as it answers.
pub(super) async fn pump_until<S>(
    link: Box<dyn FrameLink>,
    io: S,
    stats: &Stats,
    stop: impl Future<Output = ()> + Send,
) where
    S: AsyncRead + AsyncWrite + Send + Unpin,
{
    // Held while the circuit is carried: `gauges.links.hubPlainOpen`.
    let _open = crate::gauges::Held::on(&crate::gauges::links().hub_plain_open);
    let link: Arc<dyn FrameLink> = Arc::from(link);
    let (mut read, mut write) = tokio::io::split(io);
    let chunk = link.maximum_frame_bytes().clamp(1, CHUNK_BYTES);
    let up = async {
        let mut buf = vec![0u8; chunk];
        loop {
            let n = read.read(&mut buf).await.map_err(|e| e.to_string())?;
            if n == 0 {
                return Ok::<_, String>(());
            }
            // `read` never returns more than `buf` holds; `get` keeps that a checked fact.
            let read_bytes = buf.get(..n).ok_or("the read overran its buffer")?;
            link.send(Bytes::copy_from_slice(read_bytes)).await.map_err(|e| e.to_string())?;
            stats.sent.fetch_add(n as u64, Ordering::Relaxed);
            stats.records.fetch_add(1, Ordering::Relaxed);
        }
    };
    let down = async {
        while let Some(frame) = link.receive().await.map_err(|e| e.to_string())? {
            write.write_all(&frame).await.map_err(|e| e.to_string())?;
            stats.received.fetch_add(frame.len() as u64, Ordering::Relaxed);
            stats.records.fetch_add(1, Ordering::Relaxed);
        }
        Ok::<_, String>(())
    };
    tokio::select! {
        _ = up => {}
        _ = down => {}
        () = stop => {}
    }
    let _ = write.shutdown().await;
    let _ = link.close().await;
}
