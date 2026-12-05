//! Files a Chief's `tell` carries to a subagent (#44852: Chief relayed a screenshot to a running
//! chat by writing its path into the message, and the agent never saw the image).
//!
//! The tool's `attachments` (absolute paths) become one `[attached: PATH]` line each at the end of
//! the message ([`attached_lines`]), so the files stay with the text wherever a tell waits: the
//! saved inbox, an unsteered tell's next prompt, an undelivered one put back. When the tell goes
//! out as a prompt ([`tell_blocks`]), each line's file is added after the text: an image as an
//! image block the agent sees (made small enough for the model when it is too large), any other
//! file as a `resource_link` to its path. The line stays in the text, so the agent also knows the
//! path and the chat draws the image where it is named.

use base64::Engine as _;
use serde_json::{Value, json};

/// The start of the line that names an attached file.
const ATTACHED: &str = "[attached: ";
/// The most files one tell carries.
pub const MAX_FILES: usize = 16;
/// The largest image put in a prompt as it is: Claude's API refuses an image whose base64 is over
/// 5 MiB, which this is the decoded size of. A larger one is scaled down first.
const MAX_IMAGE_BYTES: u64 = (5 << 20) / 4 * 3;

/// Checks `paths` (absolute, existing files, at most [`MAX_FILES`]) and answers the lines that
/// name them, each on its own line after a blank one; empty for none.
pub fn attached_lines(paths: &[String]) -> Result<String, String> {
    if paths.len() > MAX_FILES {
        return Err(format!("tell: at most {MAX_FILES} attachments"));
    }
    let mut lines = String::new();
    for path in paths {
        let path = path.trim();
        if !path.starts_with('/') || path.contains(['\n', ']']) {
            return Err(format!("tell: attachment {path:?} must be an absolute file path"));
        }
        match std::fs::metadata(path) {
            Ok(meta) if meta.is_file() => {}
            Ok(_) => return Err(format!("tell: cannot attach {path}: not a file")),
            Err(e) => return Err(format!("tell: cannot attach {path}: {e}")),
        }
        lines.push_str(if lines.is_empty() { "\n\n" } else { "\n" });
        lines.push_str(ATTACHED);
        lines.push_str(path);
        lines.push(']');
    }
    Ok(lines)
}

/// The `tell` tool's `attachments` as the lines [`attached_lines`] makes (empty for none): files
/// go as `[attached: PATH]` lines, so they stay with the message wherever it waits.
pub fn tell_attachments(args: &Value) -> Result<String, String> {
    let paths = match args.get("attachments") {
        None | Some(Value::Null) => Vec::new(),
        Some(Value::Array(paths)) => paths
            .iter()
            .map(|p| {
                p.as_str()
                    .map(str::to_owned)
                    .ok_or_else(|| "tell: `attachments` must be absolute file paths".to_owned())
            })
            .collect::<Result<Vec<_>, _>>()?,
        Some(_) => return Err("tell: `attachments` must be an array of paths".into()),
    };
    attached_lines(&paths)
}

/// The files the `[attached: PATH]` lines of `text` name, in order.
fn attached_paths(text: &str) -> Vec<&str> {
    text.lines()
        .filter_map(|line| line.trim().strip_prefix(ATTACHED)?.strip_suffix(']'))
        .filter(|path| path.starts_with('/'))
        .take(MAX_FILES)
        .collect()
}

/// The prompt blocks of a tell: its text, then each attached file ([`attached_lines`]). A file
/// that is gone by now adds nothing; its line still names it.
pub(super) fn tell_blocks(text: &str) -> Vec<Value> {
    let mut blocks = vec![json!({"type": "text", "text": text})];
    blocks.extend(attached_paths(text).into_iter().filter_map(file_block));
    blocks
}

fn file_block(path: &str) -> Option<Value> {
    let name = std::path::Path::new(path)
        .file_name()
        .map_or_else(|| path.to_owned(), |n| n.to_string_lossy().into_owned());
    let link = || {
        json!({"type": "resource_link", "name": name, "uri": format!("file://{path}")})
    };
    let size = std::fs::metadata(path).ok().filter(|m| m.is_file())?.len();
    if size > super::image_fit::MAX_SOURCE_BYTES {
        return Some(link());
    }
    let bytes = std::fs::read(path).ok()?;
    let Some(mime) = image_type(&bytes) else { return Some(link()) };
    let (mime, bytes) = if size <= MAX_IMAGE_BYTES {
        (mime, bytes)
    } else {
        match super::image_fit::fit(&bytes, MAX_IMAGE_BYTES) {
            Ok(fitted) => ("image/jpeg", fitted.jpeg),
            Err(_) => return Some(link()),
        }
    };
    let data = base64::engine::general_purpose::STANDARD.encode(bytes);
    Some(json!({"type": "image", "mimeType": mime, "data": data}))
}

/// The image type `bytes` start with, for the types the model reads.
fn image_type(bytes: &[u8]) -> Option<&'static str> {
    match bytes {
        [0x89, b'P', b'N', b'G', ..] => Some("image/png"),
        [0xff, 0xd8, 0xff, ..] => Some("image/jpeg"),
        [b'G', b'I', b'F', b'8', ..] => Some("image/gif"),
        [b'R', b'I', b'F', b'F', _, _, _, _, b'W', b'E', b'B', b'P', ..] => Some("image/webp"),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const PNG: &[u8] = &[
        0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0x00, 0x00, 0x00, 0x0d, 0x49, 0x48, 0x44,
        0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x06, 0x00, 0x00, 0x00, 0x1f,
        0x15, 0xc4, 0x89, 0x00, 0x00, 0x00, 0x0d, 0x49, 0x44, 0x41, 0x54, 0x78, 0xda, 0x63, 0x64,
        0x60, 0xf8, 0x5f, 0x0f, 0x00, 0x02, 0x87, 0x01, 0x80, 0xeb, 0x47, 0xba, 0x92, 0x00, 0x00,
        0x00, 0x00, 0x49, 0x45, 0x4e, 0x44, 0xae, 0x42, 0x60, 0x82,
    ];

    fn dir() -> std::path::PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "tell-files-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    /// The issue's case: an image a tell names reaches the agent as an image block with the
    /// file's own bytes, and a text file as a link to its path; the lines stay in the text.
    #[test]
    fn a_tell_s_attachments_become_an_image_and_a_link_after_its_text() {
        let dir = dir();
        let shot = dir.join("shot.png");
        let log = dir.join("build.log");
        std::fs::write(&shot, PNG).unwrap();
        std::fs::write(&log, "ok\n").unwrap();
        let paths = [shot.display().to_string(), log.display().to_string()];
        let text = format!("look at this{}", attached_lines(&paths).unwrap());
        assert!(text.ends_with(&format!("[attached: {}]", log.display())), "{text}");

        let blocks = tell_blocks(&text);
        assert_eq!(blocks.len(), 3, "{blocks:?}");
        assert_eq!(blocks[0]["text"], text.as_str());
        assert_eq!(blocks[1]["type"], "image");
        assert_eq!(blocks[1]["mimeType"], "image/png");
        let data = base64::engine::general_purpose::STANDARD
            .decode(blocks[1]["data"].as_str().unwrap())
            .unwrap();
        assert_eq!(data, PNG);
        assert_eq!(blocks[2]["type"], "resource_link");
        assert_eq!(blocks[2]["uri"], format!("file://{}", log.display()));
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn a_tell_refuses_a_relative_missing_or_folder_attachment() {
        let dir = dir();
        assert!(attached_lines(&["shot.png".into()]).unwrap_err().contains("absolute"));
        let gone = dir.join("gone.png").display().to_string();
        assert!(attached_lines(&[gone]).unwrap_err().contains("cannot attach"));
        let folder = dir.display().to_string();
        assert!(attached_lines(&[folder]).unwrap_err().contains("not a file"));
        assert_eq!(attached_lines(&[]).unwrap(), "");
        // The tool's arguments: none is no lines; anything but an array of paths is refused.
        assert_eq!(tell_attachments(&json!({"id": "a1"})).unwrap(), "");
        assert!(tell_attachments(&json!({"attachments": "/x.png"})).is_err());
        assert!(tell_attachments(&json!({"attachments": [1]})).is_err());
        // A tell without attachments is its text alone.
        assert_eq!(tell_blocks("hi").len(), 1);
        let _ = std::fs::remove_dir_all(dir);
    }

    /// An image over the model's limit is scaled down to a JPEG that fits.
    #[test]
    fn a_large_image_is_made_small_enough_for_the_model() {
        let dir = dir();
        let big = dir.join("big.png");
        let png = super::super::image_fit::tests::screenshot_png(3000, 2200);
        assert!(png.len() as u64 > MAX_IMAGE_BYTES, "{}", png.len());
        std::fs::write(&big, png).unwrap();
        let blocks = tell_blocks(&format!("x\n\n[attached: {}]", big.display()));
        assert_eq!(blocks[1]["mimeType"], "image/jpeg", "{}", blocks[1]["type"]);
        let data = blocks[1]["data"].as_str().unwrap();
        assert!((data.len() as u64) <= 5 << 20, "{}", data.len());
        let _ = std::fs::remove_dir_all(dir);
    }
}
