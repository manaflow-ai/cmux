//! A Linux build's wire-only `<name>.zst` sibling: used when it decodes to the pinned bytes, and the
//! raw object downloaded instead on a missing sibling, a bad frame or other bytes. The objects are
//! `file://` URLs, so curl runs as in production without a server.

use super::*;

struct Fixture {
    root: PathBuf,
    payload: PublishedPayload,
    raw: Vec<u8>,
}

fn fixture(name: &str) -> Fixture {
    let root = crate::lock_keeper_tests::scratch(&format!("zst-{name}"));
    let objects = root.join("objects");
    std::fs::create_dir_all(&objects).unwrap();
    let raw: Vec<u8> = (0..200_000_u32).flat_map(|index| (index % 251).to_le_bytes()).collect();
    let file_name = "cmux-tui-x86_64-unknown-linux-musl";
    let payload = PublishedPayload {
        url: format!("file://{}", objects.join(file_name).display()),
        sha256: format!("{:x}", Sha256::digest(&raw)),
        size: Some(raw.len() as u64),
        cache_path: root.join("cache").join(format!("deadbeef-{file_name}")),
        ..Default::default()
    };
    std::fs::create_dir_all(root.join("cache")).unwrap();
    Fixture { root, payload, raw }
}

impl Fixture {
    fn object(&self) -> PathBuf {
        PathBuf::from(self.payload.url.strip_prefix("file://").unwrap())
    }
    fn write_raw(&self) {
        std::fs::write(self.object(), &self.raw).unwrap();
    }
    fn write_sibling(&self, bytes: &[u8]) {
        std::fs::write(format!("{}.zst", self.object().display()), bytes).unwrap();
    }
    fn download(&self) -> Result<Vec<u8>, String> {
        let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
        let path = runtime.block_on(download(&self.payload))?;
        Ok(std::fs::read(path).unwrap())
    }
    /// The cache holds the build and nothing the sibling left behind.
    fn leftovers(&self) -> Vec<String> {
        std::fs::read_dir(self.payload.cache_path.parent().unwrap())
            .unwrap()
            .flatten()
            .map(|entry| entry.file_name().to_string_lossy().into_owned())
            .filter(|name| name.contains(".zst") || name.ends_with(".partial"))
            .collect()
    }
}

impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.root);
    }
}

#[test]
fn a_sibling_that_decodes_to_the_pin_is_the_download() {
    let fixture = fixture("used");
    // No raw object: the build can only come from the sibling.
    fixture.write_sibling(&zstd::encode_all(fixture.raw.as_slice(), 19).unwrap());
    assert_eq!(fixture.download().unwrap(), fixture.raw);
    assert!(fixture.leftovers().is_empty(), "{:?}", fixture.leftovers());
}

#[test]
fn a_missing_sibling_falls_back_to_the_raw_object() {
    let fixture = fixture("missing");
    fixture.write_raw();
    assert_eq!(fixture.download().unwrap(), fixture.raw);
    assert!(fixture.leftovers().is_empty(), "{:?}", fixture.leftovers());
}

#[test]
fn a_corrupt_sibling_falls_back_to_the_raw_object() {
    let fixture = fixture("corrupt");
    fixture.write_raw();
    let mut frame = zstd::encode_all(fixture.raw.as_slice(), 3).unwrap();
    let middle = frame.len() / 2;
    frame.truncate(middle);
    fixture.write_sibling(&frame);
    assert_eq!(fixture.download().unwrap(), fixture.raw);
    assert!(fixture.leftovers().is_empty(), "{:?}", fixture.leftovers());
}

#[test]
fn a_sibling_of_other_bytes_falls_back_to_the_raw_object() {
    let fixture = fixture("other");
    fixture.write_raw();
    let mut other = fixture.raw.clone();
    if let Some(byte) = other.last_mut() {
        *byte ^= 1;
    }
    fixture.write_sibling(&zstd::encode_all(other.as_slice(), 3).unwrap());
    assert_eq!(fixture.download().unwrap(), fixture.raw);
    // A longer decode is refused as soon as it passes the signed size.
    let mut longer = fixture.raw.clone();
    longer.push(0);
    std::fs::remove_file(&fixture.payload.cache_path).unwrap();
    fixture.write_sibling(&zstd::encode_all(longer.as_slice(), 3).unwrap());
    assert_eq!(fixture.download().unwrap(), fixture.raw);
}

#[test]
fn no_raw_object_and_a_bad_sibling_is_an_error_not_a_bad_build() {
    let fixture = fixture("neither");
    fixture.write_sibling(b"not zstd");
    assert!(fixture.download().is_err());
    assert!(!fixture.payload.cache_path.exists());
}

#[test]
fn a_long_window_sibling_decodes() {
    // The publisher writes `zstd -19 --long=27`, a window past the decoder's default limit.
    let fixture = fixture("long");
    let mut encoder = zstd::stream::write::Encoder::new(Vec::new(), 19).unwrap();
    encoder.long_distance_matching(true).unwrap();
    encoder.window_log(27).unwrap();
    std::io::Write::write_all(&mut encoder, &fixture.raw).unwrap();
    fixture.write_sibling(&encoder.finish().unwrap());
    assert_eq!(fixture.download().unwrap(), fixture.raw);
}
