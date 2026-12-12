use std::fs;
use std::io::Write as _;
use std::path::Path;

use super::channel::Binary;
use super::smaller::{self, Kind, Old};
use super::store;

/// An xorshift stream of half bytes: no long repeats, and a compressor halves it (as it thirds a binary).
fn noise(seed: u64, len: usize) -> Vec<u8> {
    let mut state = seed | 1;
    (0..len)
        .map(|_| {
            state ^= state << 13;
            state ^= state >> 7;
            state ^= state << 17;
            (state >> 24) as u8 & 0x0f
        })
        .collect()
}

fn packed(new: &[u8], old: &[u8]) -> Vec<u8> {
    let mut encoder = if old.is_empty() {
        zstd::stream::write::Encoder::new(Vec::new(), 3).unwrap()
    } else {
        zstd::stream::write::Encoder::with_ref_prefix(Vec::new(), 3, old).unwrap()
    };
    encoder.long_distance_matching(true).unwrap();
    encoder.window_log(24).unwrap();
    encoder.write_all(new).unwrap();
    encoder.finish().unwrap()
}

struct Case {
    dir: tempfile::TempDir,
    old: Vec<u8>,
    new: Vec<u8>,
    bin: Binary,
    old_sha: String,
}

/// An installed build and the channel's next one: the same megabyte with a few edits.
fn case() -> Case {
    let dir = tempfile::tempdir().unwrap();
    let old = noise(7, 1 << 20);
    let mut new = old.clone();
    new[1000..1100].copy_from_slice(&noise(9, 100));
    new.extend_from_slice(&noise(11, 4096));
    fs::write(dir.path().join("old"), &old).unwrap();
    fs::write(dir.path().join("new"), &new).unwrap();
    // Read as the channel file gives it, so a field the channel gains does not touch this.
    let bin: Binary = serde_json::from_value(serde_json::json!({
        "url": "https://files.cmux.com/cmux-tui/c/machine/cmux-tui-t",
        "sha256": store::sha256_file(&dir.path().join("new")).unwrap(),
        "size": new.len(),
    }))
    .unwrap();
    let old_sha = store::sha256_file(&dir.path().join("old")).unwrap();
    Case { dir, old, new, bin, old_sha }
}

/// A `get` that serves `files` by URL and records every URL asked for.
fn server<'a>(
    files: &'a [(String, Vec<u8>)],
    asked: &'a mut Vec<String>,
) -> impl FnMut(&Binary, &Path) -> Result<(), String> + 'a {
    move |bin, to| {
        asked.push(bin.url.clone());
        let body = files.iter().find(|(url, _)| *url == bin.url).ok_or("404")?;
        if body.1.len() as u64 > bin.size {
            return Err("over the size limit".to_owned());
        }
        fs::write(to, &body.1).map_err(|e| e.to_string())
    }
}

#[test]
fn a_patch_from_the_installed_build_rebuilds_the_binary() {
    let case = case();
    let patch = packed(&case.new, &case.old);
    // The point of the patch: a hundredth of the binary here.
    assert!(patch.len() * 100 < case.new.len(), "{} of {}", patch.len(), case.new.len());
    let files = [(format!("{}.from-{}.zst", case.bin.url, case.old_sha), patch)];
    let (mut asked, file) = (Vec::new(), case.dir.path().join("download"));
    let old = Old { sha256: &case.old_sha, file: &case.dir.path().join("old") };
    let kind = smaller::stage(&case.bin, Some(&old), &file, None, &mut server(&files, &mut asked));
    assert_eq!(kind, Some(Kind::Patch));
    assert_eq!(fs::read(&file).unwrap(), case.new);
    assert_eq!(asked, vec![files[0].0.clone()]);
    assert!(!case.dir.path().join("download.zst").exists());
}

#[test]
fn with_no_patch_the_compressed_binary_rebuilds_it() {
    let case = case();
    let files = [(format!("{}.zst", case.bin.url), packed(&case.new, &[]))];
    let (mut asked, file) = (Vec::new(), case.dir.path().join("download"));
    let old = Old { sha256: &case.old_sha, file: &case.dir.path().join("old") };
    let kind = smaller::stage(&case.bin, Some(&old), &file, None, &mut server(&files, &mut asked));
    assert_eq!(kind, Some(Kind::Packed));
    assert_eq!(fs::read(&file).unwrap(), case.new);
    assert_eq!(asked.len(), 2, "the patch first, then the compressed binary: {asked:?}");
    // A machine with no installed copy in the store asks only for the compressed binary.
    let (mut asked, file) = (Vec::new(), case.dir.path().join("second"));
    let gone = Old { sha256: &case.old_sha, file: &case.dir.path().join("missing") };
    let kind = smaller::stage(&case.bin, Some(&gone), &file, None, &mut server(&files, &mut asked));
    assert_eq!((kind, asked.len()), (Some(Kind::Packed), 1));
}

#[test]
fn a_file_that_gives_other_bytes_is_never_kept() {
    let case = case();
    let mut other = case.new.clone();
    other[5] ^= 1;
    let mut longer = case.new.clone();
    longer.extend_from_slice(&[0; 64]);
    let files = [
        // Same size, another sha256; then valid zstd of a longer file.
        (format!("{}.from-{}.zst", case.bin.url, case.old_sha), packed(&other, &case.old)),
        (format!("{}.zst", case.bin.url), packed(&longer, &[])),
    ];
    let (mut asked, file) = (Vec::new(), case.dir.path().join("download"));
    let old = Old { sha256: &case.old_sha, file: &case.dir.path().join("old") };
    let kind = smaller::stage(&case.bin, Some(&old), &file, None, &mut server(&files, &mut asked));
    assert_eq!(kind, None);
    assert_eq!(asked.len(), 2);
    assert!(!file.exists() && !case.dir.path().join("download.zst").exists());
    // Not zstd at all, and nothing published: the same answer.
    let junk = [(format!("{}.zst", case.bin.url), b"<html>not found</html>".to_vec())];
    for files in [&junk[..], &[]] {
        let mut asked = Vec::new();
        assert_eq!(
            smaller::stage(&case.bin, None, &file, None, &mut server(files, &mut asked)),
            None
        );
        assert!(!file.exists());
    }
}

#[test]
fn a_machine_short_of_memory_skips_the_file_it_cannot_decode() {
    let case = case();
    let files = [
        (format!("{}.from-{}.zst", case.bin.url, case.old_sha), packed(&case.new, &case.old)),
        (format!("{}.zst", case.bin.url), packed(&case.new, &[])),
    ];
    let old = Old { sha256: &case.old_sha, file: &case.dir.path().join("old") };
    let needs: Vec<u64> = smaller::tries(&case.bin, Some(&old)).iter().map(|t| t.2).collect();
    assert!(needs[0] > needs[1], "{needs:?}");
    // Room for the compressed binary's decode, not the patch's.
    let (mut asked, file) = (Vec::new(), case.dir.path().join("download"));
    let got = smaller::stage(
        &case.bin,
        Some(&old),
        &file,
        Some(needs[1]),
        &mut server(&files, &mut asked),
    );
    assert_eq!((got, asked.as_slice()), (Some(Kind::Packed), &[files[1].0.clone()][..]));
    // Room for neither: nothing is asked for.
    let mut asked = Vec::new();
    let got = smaller::stage(
        &case.bin,
        Some(&old),
        &file,
        Some(1 << 20),
        &mut server(&files, &mut asked),
    );
    assert_eq!((got, asked.len()), (None, 0));
}

#[test]
fn no_patch_from_the_build_itself() {
    let case = case();
    let same = Old { sha256: &case.bin.sha256, file: &case.dir.path().join("new") };
    let tries = smaller::tries(&case.bin, Some(&same));
    assert_eq!(tries.iter().map(|t| t.0).collect::<Vec<_>>(), vec![Kind::Packed]);
    assert_eq!(tries[0].1, format!("{}.zst", case.bin.url));
}

#[test]
fn memory_available_reads_the_meminfo_line() {
    let meminfo =
        "MemTotal:       16000000 kB\nMemFree:          100 kB\nMemAvailable:    2048 kB\n";
    assert_eq!(smaller::parse_memory_available(meminfo), Some(2048 * 1024));
    assert_eq!(smaller::parse_memory_available("MemTotal: 1 kB\n"), None);
}

/// The files CI publishes are made by the zstd command line
/// (scripts/cas/machine_update_files.py): the same flags here. Skipped on a
/// machine with no `zstd`.
#[test]
fn files_made_by_the_zstd_command_line_rebuild_the_binary() {
    let case = case();
    let at = |name: &str| case.dir.path().join(name);
    let zstd = |args: &[&str], out: &str| {
        std::process::Command::new("zstd")
            .args(["-q", "-f"])
            .args(args)
            .arg(at("new"))
            .arg("-o")
            .arg(at(out))
            .status()
            .is_ok_and(|status| status.success())
    };
    let from = format!("--patch-from={}", at("old").display());
    if !zstd(&["-19", "--long=31", &from], "patch") || !zstd(&["-19", "--long=27"], "packed") {
        eprintln!("skip: no zstd command line here");
        return;
    }
    let files = [
        (format!("{}.from-{}.zst", case.bin.url, case.old_sha), fs::read(at("patch")).unwrap()),
        (format!("{}.zst", case.bin.url), fs::read(at("packed")).unwrap()),
    ];
    let old = Old { sha256: &case.old_sha, file: &at("old") };
    for (old, want) in [(Some(&old), Kind::Patch), (None, Kind::Packed)] {
        let (mut asked, file) = (Vec::new(), at("download"));
        let kind = smaller::stage(&case.bin, old, &file, None, &mut server(&files, &mut asked));
        assert_eq!(kind, Some(want));
        assert_eq!(fs::read(&file).unwrap(), case.new);
    }
}
