//! What a moved chat keeps of the attachments a person pasted or uploaded into it, measured with
//! the uploads' bundling off (the default) and on (`ACPMUX_MOVE_UPLOADS=1`, #64332).
//!
//! Leo, 2026-12-01, on moving chats to Cloud and back: "how about uploading/pasting attachments
//! and such as well". `hub/transfer_uploads.rs` keeps the bundling flagged "until it is
//! measured"; this is that measurement. Each kind is a cell, checked on the target:
//!
//! - `pasted-image`: an image pasted into a prompt (inline base64, kept by content hash);
//! - `uploaded-image`, `uploaded-pdf`, `pasted-text`: files sent by reference
//!   (`_acpmux/file_put_*`, then a prompt naming the upload), as the app sends a dropped file,
//!   a screenshot past the inline room, or a long paste turned into a file;
//! - `upload-resolves`: a prompt on the target naming one of those uploads again, as a queued
//!   prompt or a person's "look at that file again" does;
//! - `pending-composer-image`: an image in the composer, not sent yet (RFD 0138).
//!
//! Each run prints `MOVE-ATTACH flag=<0|1> <cell> green|red: why`, then one
//! `MOVE-ATTACH flag=<0|1> uploads=<bytes> move_ms=<ms>` line. Only flag on must be all green:
//! flag off is the default whose losses this measures.
use super::*;
use base64::Engine as _;

/// `hub/file_uploads.rs` `CHUNK_BYTES`.
const CHUNK: usize = 512 << 10;

fn b64(bytes: &[u8]) -> String {
    base64::engine::general_purpose::STANDARD.encode(bytes)
}

/// `n` bytes starting with `magic`, distinct per `seed`.
fn file_bytes(magic: &[u8], n: usize, seed: u8) -> Vec<u8> {
    let mut bytes = magic.to_vec();
    bytes.extend((0..n.saturating_sub(magic.len())).map(|i| (i as u8).wrapping_mul(31) ^ seed));
    bytes
}

impl Rpc {
    /// Uploads `bytes` as `name` to chat `session` in chunks; answers its upload id.
    async fn upload(&mut self, session: &str, name: &str, bytes: &[u8]) -> String {
        let begin = json!({"sessionId": session, "fileName": name, "size": bytes.len()});
        let begun = self.call("_acpmux/file_put_begin", begin).await;
        let id = begun["uploadId"].as_str().unwrap_or_else(|| panic!("{begun}")).to_owned();
        for (n, chunk) in bytes.chunks(CHUNK).enumerate() {
            let put = json!({"sessionId": session, "uploadId": id, "offset": n * CHUNK, "data": b64(chunk)});
            self.call("_acpmux/file_put_chunk", put).await;
        }
        let finish =
            json!({"sessionId": session, "uploadId": id, "fileName": name, "size": bytes.len()});
        self.call("_acpmux/file_put_finish", finish).await;
        id
    }
}

/// A prompt block naming upload `id`: an image block for an image, a link for any other file.
fn upload_ref(id: &str, name: &str, mime: &str) -> Value {
    let upload = json!({"acpmux": {"upload": {"uploadId": id, "fileName": name}}});
    if mime.starts_with("image/") {
        json!({"type": "image", "mimeType": mime, "name": name, "_meta": upload})
    } else {
        json!({"type": "resource_link", "uri": format!("acpmux-upload:{id}"), "name": name,
            "mimeType": mime, "_meta": upload})
    }
}

/// The bytes of upload `id` named `name` that daemon `home` keeps for chat `session`.
fn kept_upload(home: &Path, session: &str, id: &str, name: &str) -> Option<Vec<u8>> {
    std::fs::read(home.join("uploads").join(session).join(id).join(name)).ok()
}

struct Cells {
    flag: &'static str,
    red: Vec<String>,
}

impl Cells {
    fn check(&mut self, cell: &str, green: bool, why: impl std::fmt::Display) {
        let verdict = if green { "green" } else { "red" };
        eprintln!("MOVE-ATTACH flag={} {cell} {verdict}: {why}", self.flag);
        if !green {
            self.red.push(format!("{cell}: {why}"));
        }
    }
}

/// One chat with every kind of attachment, moved; `big` bytes in its uploaded PDF. Answers the
/// red cells.
async fn move_with_attachments(flag: &'static str, big: usize) -> Vec<String> {
    let tag = format!("ma{flag}-{}", big >> 20);
    let target = Daemon::start(&format!("{tag}-t")).await;
    let vars = [("ACPMUX_MOVE_UPLOADS", flag)];
    let source =
        Daemon::with_env(&format!("{tag}-s"), Some(&target), json!({}), &vars, "approve-all").await;
    let cwd = source.home.join("project");
    std::fs::create_dir(&cwd).unwrap();
    let mut src = Rpc::connect(&source.socket).await;
    let made = src.call("session/new", json!({"cwd": cwd, "mcpServers": []})).await;
    let id = made["sessionId"].as_str().unwrap().to_owned();
    let id = id.as_str();

    // A pasted image, inline.
    let pasted = file_bytes(b"\x89PNG\r\n\x1a\n", 64 << 10, 1);
    src.call(
        "session/prompt",
        json!({"sessionId": id, "prompt": [{"type": "text", "text": "pasted"},
            {"type": "image", "mimeType": "image/png", "data": b64(&pasted)}]}),
    )
    .await;
    // Kept by its SHA-256 (`hub/prompt_images.rs`).
    let pasted_id = {
        use sha2::Digest as _;
        format!("{:x}", sha2::Sha256::digest(&pasted))
    };

    // Files by reference, as the app sends dropped files and long pastes.
    let files = [
        ("uploaded-image", "screen.png", "image/png", file_bytes(b"\x89PNG\r\n\x1a\n", 8 << 20, 2)),
        ("uploaded-pdf", "spec.pdf", "application/pdf", file_bytes(b"%PDF-1.7\n", big, 3)),
        ("pasted-text", "Pasted text.txt", "text/plain", file_bytes(b"line ", 200 << 10, 4)),
    ];
    let mut uploads = Vec::new();
    let mut blocks = vec![json!({"type": "text", "text": "uploaded"})];
    for (cell, name, mime, bytes) in &files {
        let upload = src.upload(id, name, bytes).await;
        blocks.push(upload_ref(&upload, name, mime));
        uploads.push((*cell, *name, *mime, upload, bytes));
    }
    src.call("session/prompt", json!({"sessionId": id, "prompt": blocks})).await;
    let upload_bytes: usize = files.iter().map(|f| f.3.len()).sum();

    // An image in the composer, not sent.
    let set = src
        .call(
            "_acpmux/composer_set",
            json!({"sessionId": id, "surface": {"id": "mac", "name": "Mac"}, "text": "and this",
                "images": [{"type": "image", "mimeType": "image/png", "name": "draft.png",
                    "data": b64(&file_bytes(b"\x89PNG\r\n\x1a\n", 32 << 10, 5))}]}),
        )
        .await;
    let draft_id = set["images"][0]["id"].as_str().expect("the draft image's id").to_owned();

    let destination = target.home.join("arrived");
    let mut command = daemon_env::tokio_command(&source.home, daemon_env::Agents::Deny);
    command
        .args(["--json", "session", "move", id, "--machine", "target", "--cwd"])
        .arg(&destination)
        .env(
            "PATH",
            format!("{}:{}", source.home.join("bin").display(), daemon_env::bare_path(&[])),
        )
        .env("ACPMUX_HOME", &source.home)
        .env("ACPMUX_SOCKET", &source.socket)
        .kill_on_drop(true);
    let started = std::time::Instant::now();
    let out = tokio::time::timeout(Duration::from_secs(120), command.output())
        .await
        .expect("session move completed")
        .expect("run session move");
    let took = started.elapsed();
    assert!(
        out.status.success(),
        "stdout={} stderr={}",
        String::from_utf8_lossy(&out.stdout),
        String::from_utf8_lossy(&out.stderr)
    );
    let receipt: Value = serde_json::from_slice(&out.stdout).unwrap();
    assert_eq!(receipt["moves"][0]["moved"], true, "{receipt}");

    let mut cells = Cells { flag, red: Vec::new() };
    let mut dst = Rpc::connect(&target.socket).await;
    dst.call(
        "_acpmux/wait",
        json!({"sessions": [id], "until": ["ready"], "all": true, "timeoutMs": 20000}),
    )
    .await;
    let read = dst.try_call("_acpmux/attachment", json!({"sessionId": id, "id": pasted_id})).await;
    let same = read.as_ref().is_ok_and(|r| r["data"] == b64(&pasted));
    cells.check("pasted-image", same, format!("{:?}", read.as_ref().err()));
    for (cell, name, _, upload, bytes) in &uploads {
        let kept = kept_upload(&target.home, id, upload, name);
        let why = match &kept {
            None => "not on the target".to_owned(),
            Some(k) => format!("{} of {} bytes", k.len(), bytes.len()),
        };
        cells.check(cell, kept.as_deref() == Some(bytes.as_slice()), why);
    }
    let (_, name, mime, upload, _) = &uploads[1];
    let again = dst
        .try_call(
            "session/prompt",
            json!({"sessionId": id, "prompt": [{"type": "text", "text": "again"},
                upload_ref(upload, name, mime)]}),
        )
        .await;
    cells.check("upload-resolves", again.is_ok(), format!("{:?}", again.as_ref().err()));
    let composers = dst.call("_acpmux/composers", json!({"sessionId": id})).await;
    let draft = dst.try_call("_acpmux/attachment", json!({"sessionId": id, "id": draft_id})).await;
    cells.check(
        "pending-composer-image",
        composers["composers"][0]["images"][0]["id"] == draft_id.as_str() && draft.is_ok(),
        format!("{composers} {:?}", draft.as_ref().err()),
    );
    eprintln!(
        "MOVE-ATTACH flag={flag} uploads={upload_bytes} move_ms={} red={}",
        took.as_millis(),
        cells.red.len()
    );
    cells.red
}

#[tokio::test]
async fn a_moved_chat_with_bundling_off_names_what_it_leaves_behind() {
    // The default: measured, not asserted green.
    let red = move_with_attachments("0", 1 << 20).await;
    eprintln!("MOVE-ATTACH flag=0 red cells: {red:#?}");
}

#[tokio::test]
async fn a_moved_chat_with_bundling_on_keeps_every_attachment() {
    for big in [1 << 20, 32 << 20, 128 << 20] {
        let red = move_with_attachments("1", big).await;
        assert!(red.is_empty(), "red cells with ACPMUX_MOVE_UPLOADS=1, {big} bytes: {red:#?}");
    }
}
