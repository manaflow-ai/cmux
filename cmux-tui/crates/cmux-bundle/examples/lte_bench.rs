//! Before and after for the ultra-connectivity scoreboard's data-class rows, through cmux-fault's
//! deterministic link shaper (a TCP proxy playing a phone's link, `link-profiles.json`).
//!
//! `cargo run -p cmux-bundle --example lte_bench --release -- [profile] [seed] [MiB]`
//!
//! Rows, each as "today" (the bytes sent whole, as the link's `upload`/`file` services do) against
//! "bundle" (offer, want, only the lacking chunks):
//! - re-sent attachment: the far end already holds it;
//! - attachment open: the phone already holds the attachment's chunks (it sent it, or opened it before);
//! - history page: a page re-read after a few new events were appended (bytes the reader lacks: the tail);
//! - first send: nothing on the far end (bundle must not be slower).
//!
//! Each message on the wire is `[u32 BE length][bytes]`; the "Mac" answers each request message with one
//! reply message, and the timer runs from the first byte written to the last reply read.

use cmux_bundle::store::MemStore;
use cmux_bundle::sync::{BATCH_BYTES, Receiver, Sender};
use cmux_bundle::{Kind, PairKey};
use cmux_fault::shaper::{ProfileFile, Shaper};
use cmux_fault::trace::Trace;
use std::sync::Arc;
use std::time::{Duration, Instant};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::Mutex;

type BenchResult<T> = Result<T, Box<dyn std::error::Error + Send + Sync>>;

async fn write_msg(s: &mut TcpStream, b: &[u8]) -> BenchResult<()> {
    let len = u32::try_from(b.len())?;
    s.write_all(&len.to_be_bytes()).await?;
    s.write_all(b).await?;
    Ok(())
}

async fn read_msg(s: &mut TcpStream) -> Option<Vec<u8>> {
    let mut len = [0u8; 4];
    s.read_exact(&mut len).await.ok()?;
    let size = usize::try_from(u32::from_be_bytes(len)).ok()?;
    let mut b = vec![0u8; size];
    s.read_exact(&mut b).await.ok()?;
    Some(b)
}

async fn read_msg_required(s: &mut TcpStream) -> BenchResult<Vec<u8>> {
    read_msg(s).await.ok_or_else(|| "unexpected EOF reading message".into())
}

/// The far end. Requests: `R<bytes>` raw upload (reply `ok`); `O<offer>` (reply want); `C<chunks>` (reply
/// `ok`); `G<n>` raw download of the stored blob n (reply bytes); `M<n>` the offer for blob n (reply
/// offer), then `W<want>` (reply chunks messages, then an empty message).
struct Far {
    key: PairKey,
    store: MemStore,
    blobs: Vec<Vec<u8>>,
    rx: Option<Receiver>,
    tx: Option<Sender>,
}

async fn serve(far: Arc<Mutex<Far>>, mut s: TcpStream) -> BenchResult<()> {
    s.set_nodelay(true).ok();
    while let Some(msg) = read_msg(&mut s).await {
        let mut f = far.lock().await;
        let f = &mut *f;
        let Some((&tag, body)) = msg.split_first() else {
            break;
        };
        match tag {
            b'R' => write_msg(&mut s, b"ok").await?,
            b'O' => {
                let r = Receiver::on_offer(&f.key, body)?;
                let want = r.want(&f.store);
                f.rx = Some(r);
                write_msg(&mut s, &want).await?;
            }
            b'C' => {
                let rx = f.rx.as_ref().ok_or("missing receiver state")?;
                rx.on_chunks(body, &mut f.store)?;
                write_msg(&mut s, b"ok").await?;
            }
            b'G' => {
                let idx = usize::from(*body.first().ok_or("missing blob index")?);
                let blob = f.blobs.get(idx).ok_or("blob index out of range")?.clone();
                write_msg(&mut s, &blob).await?;
            }
            b'M' => {
                let idx = usize::from(*body.first().ok_or("missing blob index")?);
                let blob = f.blobs.get(idx).ok_or("blob index out of range")?.clone();
                let tx = Sender::new(&f.key, Kind::Attachment, &blob, &mut f.store)?;
                write_msg(&mut s, &tx.offer()).await?;
                f.tx = Some(tx);
            }
            b'W' => {
                let tx = f.tx.as_ref().ok_or("missing sender state")?;
                let msgs = tx.on_want(body, &f.store, BATCH_BYTES)?;
                for m in msgs {
                    write_msg(&mut s, &m).await?;
                }
                write_msg(&mut s, b"").await?;
            }
            _ => break,
        }
    }
    Ok(())
}

fn tagged(tag: u8, body: &[u8]) -> Vec<u8> {
    let mut v = Vec::with_capacity(body.len().saturating_add(1));
    v.push(tag);
    v.extend_from_slice(body);
    v
}

/// Phone uploads `data` raw. Returns the time.
async fn raw_up(s: &mut TcpStream, data: &[u8]) -> BenchResult<Duration> {
    let t = Instant::now();
    write_msg(s, &tagged(b'R', data)).await?;
    let _ = read_msg_required(s).await?;
    Ok(t.elapsed())
}

/// Phone sends `data` as a bundle. Returns (time, bytes sent up).
async fn bundle_up(
    s: &mut TcpStream,
    key: &PairKey,
    store: &mut MemStore,
    data: &[u8],
) -> BenchResult<(Duration, usize)> {
    let t = Instant::now();
    let tx = Sender::new(key, Kind::Attachment, data, store)?;
    let offer = tagged(b'O', &tx.offer());
    let mut sent = offer.len();
    write_msg(s, &offer).await?;
    let want = read_msg_required(s).await?;
    // Chunk messages stream back to back (no ack per batch); the acks are read after the last one.
    let msgs = tx.on_want(&want, store, BATCH_BYTES)?;
    for m in &msgs {
        let m = tagged(b'C', m);
        sent = sent.saturating_add(m.len());
        write_msg(s, &m).await?;
    }
    for _ in &msgs {
        let _ = read_msg_required(s).await?;
    }
    Ok((t.elapsed(), sent))
}

/// Phone downloads blob `n` raw.
async fn raw_down(s: &mut TcpStream, n: u8) -> BenchResult<(Duration, usize)> {
    let t = Instant::now();
    write_msg(s, &[b'G', n]).await?;
    let b = read_msg_required(s).await?;
    Ok((t.elapsed(), b.len()))
}

/// Phone opens blob `n` as a bundle against its own store.
async fn bundle_down(
    s: &mut TcpStream,
    key: &PairKey,
    store: &mut MemStore,
    n: u8,
) -> BenchResult<(Duration, usize, Vec<u8>)> {
    let t = Instant::now();
    write_msg(s, &[b'M', n]).await?;
    let offer = read_msg_required(s).await?;
    let r = Receiver::on_offer(key, &offer)?;
    let mut got = offer.len();
    write_msg(s, &tagged(b'W', &r.want(store))).await?;
    loop {
        let m = read_msg_required(s).await?;
        if m.is_empty() {
            break;
        }
        got = got.saturating_add(m.len());
        r.on_chunks(&m, store)?;
    }
    let bytes = r.assemble(store)?;
    Ok((t.elapsed(), got, bytes))
}

fn noise(len: usize, seed: u64) -> Vec<u8> {
    let mut s = seed | 1;
    (0..len)
        .map(|_| {
            s ^= s << 13;
            s ^= s >> 7;
            s ^= s << 17;
            let [b, ..] = s.to_le_bytes();
            b
        })
        .collect()
}

/// A JSONL history page: `n` events of agent chat (text compresses like a real transcript, not noise).
fn history(n: usize) -> Vec<u8> {
    let mut out = Vec::new();
    for i in 0..n {
        let line = i.wrapping_mul(7).checked_rem(900).unwrap_or(0);
        let dgram = i.wrapping_mul(13) & 4095;
        out.extend_from_slice(
            format!(
                "{{\"seq\":{i},\"kind\":\"agent_message_chunk\",\"text\":\"Reading crates/cmux-wg/src/pacing.rs line {line} to see how the class queue orders datagram {dgram} behind the input lane\"}}\n"
            )
            .as_bytes(),
        );
    }
    out
}

fn ms(d: Duration) -> f64 {
    d.as_secs_f64() * 1000.0
}

#[tokio::main(flavor = "multi_thread", worker_threads = 4)]
async fn main() -> BenchResult<()> {
    let args: Vec<String> = std::env::args().collect();
    let profile_name = args.get(1).map_or("lte", String::as_str);
    let seed: u64 = args.get(2).and_then(|s| s.parse().ok()).unwrap_or(1);
    let mib: usize = args.get(3).and_then(|s| s.parse().ok()).unwrap_or(4);
    let profile =
        ProfileFile::builtin().get(profile_name).ok_or("a profile in link-profiles.json")?.clone();
    let label = format!("{}@{}", profile.name, profile.version);

    let key = PairKey::derive(&[0x42; 32]);
    let attachment = noise(mib.saturating_mul(1 << 20), seed);
    let page_before = history(20_000);
    let mut page_after = page_before.clone();
    let full_after = history(20_040);
    let tail = full_after.get(page_before.len()..).ok_or("history tail out of range")?;
    page_after.extend_from_slice(tail);
    let far = Arc::new(Mutex::new(Far {
        key: key.clone(),
        store: MemStore::default(),
        blobs: vec![attachment.clone(), page_after.clone()],
        rx: None,
        tx: None,
    }));
    let listener = TcpListener::bind("127.0.0.1:0").await?;
    let upstream = listener.local_addr()?;
    {
        let far = far.clone();
        tokio::spawn(async move {
            while let Ok((s, _)) = listener.accept().await {
                let far = far.clone();
                tokio::spawn(async move {
                    let _ = serve(far, s).await;
                });
            }
        });
    }
    let trace = Trace::default();
    let shaper = Shaper::start(upstream, profile, seed, &trace).await?;
    let mut s = TcpStream::connect(shaper.addr()).await?;
    s.set_nodelay(true).ok();
    let mut phone = MemStore::default();

    // First send.
    let raw_first = raw_up(&mut s, &attachment).await?;
    let (bundle_first, first_bytes) = bundle_up(&mut s, &key, &mut phone, &attachment).await?;
    // Re-sent attachment (the far end has it now).
    let raw_resend = raw_up(&mut s, &attachment).await?;
    let (bundle_resend, resend_bytes) = bundle_up(&mut s, &key, &mut phone, &attachment).await?;
    // Attachment open: the phone holds the chunks (it sent it).
    let (raw_open, raw_open_bytes) = raw_down(&mut s, 0).await?;
    let (bundle_open, open_bytes, opened) = bundle_down(&mut s, &key, &mut phone, 0).await?;
    if opened != attachment {
        return Err("opened attachment mismatch".into());
    }
    // History page: the phone read the page before 40 events were appended.
    let mut tmp = MemStore::default();
    let _ = Sender::new(&key, Kind::HistoryPage, &page_before, &mut tmp)?;
    for id in tmp_ids(&key, &page_before) {
        phone_put(&mut phone, &tmp, &id)?;
    }
    let (raw_page, raw_page_bytes) = raw_down(&mut s, 1).await?;
    let (bundle_page, page_bytes, page) = bundle_down(&mut s, &key, &mut phone, 1).await?;
    if page != page_after {
        return Err("assembled history page mismatch".into());
    }

    let row = |name: &str, before: Duration, before_b: usize, after: Duration, after_b: usize| {
        println!(
            "{{\"profile\":\"{label}\",\"seed\":{seed},\"row\":\"{name}\",\"today_ms\":{:.0},\"today_bytes\":{before_b},\"bundle_ms\":{:.0},\"bundle_bytes\":{after_b}}}",
            ms(before),
            ms(after)
        );
    };
    row("first send", raw_first, attachment.len(), bundle_first, first_bytes);
    row("re-sent attachment", raw_resend, attachment.len(), bundle_resend, resend_bytes);
    row("attachment open (phone holds it)", raw_open, raw_open_bytes, bundle_open, open_bytes);
    row("history page after +40 events", raw_page, raw_page_bytes, bundle_page, page_bytes);
    // The link deflates today; the page's compressed size is the floor a whole resend could reach.
    let z = zstd::bulk::compress(&page_after, 3)?.len();
    println!(
        "{{\"profile\":\"{label}\",\"row\":\"history page compressed whole (zstd 3)\",\"bytes\":{z}}}"
    );
    Ok(())
}

fn tmp_ids(key: &PairKey, data: &[u8]) -> Vec<cmux_bundle::ChunkId> {
    cmux_bundle::cdc::chunks(data).map(|c| key.chunk_id(c)).collect()
}

fn phone_put(phone: &mut MemStore, from: &MemStore, id: &cmux_bundle::ChunkId) -> BenchResult<()> {
    use cmux_bundle::store::Store as _;
    let sealed = from.get(id)?.ok_or("missing chunk in temporary store")?;
    phone.put(id, &sealed)?;
    Ok(())
}
