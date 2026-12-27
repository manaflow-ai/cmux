use super::*;
use flate2::{Compression, read::GzDecoder, write::GzEncoder};

enum Of<'a> {
    File(&'a str),
    Link(&'a str),
    Hard(&'a str),
    Odd(EntryType),
}

/// A pack as another machine may answer it: names are written raw, as no honest `tar` would.
fn packed(entries: &[(&str, Of<'_>)]) -> Vec<u8> {
    let mut out = tar::Builder::new(GzEncoder::new(Vec::new(), Compression::fast()));
    for (name, of) in entries {
        let mut header = tar::Header::new_gnu();
        header.set_mode(0o4755);
        header.as_mut_bytes()[..name.len()].copy_from_slice(name.as_bytes());
        let (kind, to, data) = match of {
            Of::File(text) => (EntryType::Regular, "", *text),
            Of::Link(to) => (EntryType::Symlink, *to, ""),
            Of::Hard(to) => (EntryType::Link, *to, ""),
            Of::Odd(kind) => (*kind, "", "x"),
        };
        header.set_entry_type(kind);
        header.as_mut_bytes()[157..157 + to.len()].copy_from_slice(to.as_bytes());
        header.set_size(data.len() as u64);
        header.set_cksum();
        out.append(&header, data.as_bytes()).unwrap();
    }
    out.into_inner().unwrap().finish().unwrap()
}

fn names(pack: &[u8]) -> Vec<String> {
    let mut archive = tar::Archive::new(GzDecoder::new(pack));
    let entries = archive.entries().unwrap();
    entries.map(|e| e.unwrap().path().unwrap().display().to_string()).collect()
}

fn kept(entries: &[(&str, Of<'_>)]) -> (Vec<String>, LeftOut) {
    let (pack, left) = clean(&packed(entries), 1 << 20).unwrap();
    (names(&pack), left)
}

#[test]
fn no_part_of_a_repository_comes_however_it_is_spelled() {
    use Of::{File, Hard, Link};
    let (names, left) = kept(&[
        ("./a.txt", File("a")),
        ("./.git/config", File("x")),
        ("./sub/.GIT/hooks/post-checkout", File("x")),
        ("./tree/.git", File("gitdir: ../elsewhere")),
        ("./link/.git", Link("../a")),
        ("./odd/.g\u{200c}it/config", File("x")),
        ("./out", Hard("./.git/config")),
        ("./.gitignore", File("target")),
        ("./x.git/readme", File("kept")),
    ]);
    assert_eq!(names, ["a.txt", ".gitignore", "x.git/readme"]);
    let folders: Vec<_> = left.repositories.iter().map(String::as_str).collect();
    assert_eq!(folders, [".", "link", "odd", "sub", "tree"]);
    assert_eq!(left.other, ["out"]);
}

/// git takes a folder for a repository by what it holds, whatever its name is.
#[test]
fn a_repository_with_a_plain_name_loses_what_makes_it_one() {
    use Of::{File, Link};
    let (names, left) = kept(&[
        ("whole/Head", File("ref: refs/heads/main")),
        ("whole/config", File("x")),
        ("whole/objects/aa/b", File("x")),
        ("whole/refs", Link("elsewhere")),
        ("shared/HEAD", Link("refs/heads/main")),
        ("shared/commondir", File("../whole")),
        // Any one of them is enough: this side cannot know each spelling a disk reads as one.
        ("some/HEAD", File("ref: refs/heads/main")),
        ("some/objects/list", File("x")),
        ("long/HEAD", File("ref: refs/heads/main")),
        ("long/ref\u{17f}/k", File("x")),
        ("joined/HEAD", File("ref: refs/heads/main")),
        ("joined/con\u{fb01}g", File("x")),
        ("notes/HEAD", File("only a file")),
        ("notes/list", File("x")),
    ]);
    assert_eq!(names, ["notes/HEAD", "notes/list"]);
    assert_eq!(
        left.repositories,
        ["joined", "long", "shared", "some", "whole"].map(str::to_owned).into()
    );
}

#[test]
fn a_pack_that_writes_outside_its_folder_is_refused_whole() {
    use Of::{File, Link};
    for bad in [
        &[("../out", File("x"))][..],
        &[("a/../../out", File("x"))],
        &[("/tmp/out", File("x"))],
        &[("way", Link("/tmp")), ("way/out", File("x"))],
        // Later in the pack, and in another case.
        &[("Way/out", File("x")), ("way", Link("/tmp"))],
        &[("f", Link("/tmp/out")), ("F", File("x"))],
    ] {
        assert!(clean(&packed(bad), 1 << 20).is_err(), "{:?}", bad[0].0);
    }
}

#[test]
fn plain_links_stay_and_odd_files_and_modes_do_not() {
    use Of::{File, Hard, Link, Odd};
    let (pack, left) = clean(
        &packed(&[
            ("run", File("#!/bin/sh")),
            ("again", Hard("run")),
            ("out", Hard("../out")),
            ("link", Link("run")),
            ("pipe", Odd(EntryType::Fifo)),
            ("whole", Odd(EntryType::Continuous)),
            ("disk", Odd(EntryType::Block)),
            ("new", Odd(EntryType::new(b'Z'))),
        ]),
        1 << 20,
    )
    .unwrap();
    assert_eq!(names(&pack), ["run", "link"]);
    assert_eq!(left.other, ["again", "out", "pipe", "whole", "disk", "new"]);
    let mut archive = tar::Archive::new(GzDecoder::new(&pack[..]));
    let first = archive.entries().unwrap().next().unwrap().unwrap();
    assert_eq!(first.header().mode().unwrap(), 0o755, "no set-uid bit");
}

#[test]
fn a_small_pack_of_a_huge_file_is_refused() {
    let big = "0".repeat(3 << 20);
    let pack = packed(&[("big", Of::File(&big))]);
    assert!(pack.len() < 1 << 20);
    let why = format!("{:#}", clean(&pack, 1 << 20).unwrap_err());
    assert!(why.contains("unpacked"), "{why}");
    assert!(clean(&pack, 4 << 20).is_ok());
}

#[test]
fn the_person_is_told_what_did_not_come_and_that_the_original_stays() {
    let at = Path::new("/there/work");
    assert_eq!(LeftOut::default().notice(at), None);
    let both = LeftOut {
        repositories: [".".to_owned(), "sub\u{1b}[2J".to_owned()].into(),
        other: vec!["pipe".to_owned()],
    };
    assert_eq!(
        both.notice(at).unwrap(),
        "this is not a complete copy of /there/work. Its git history and settings did not come: \
         . sub\\u{1b}[2J. These are no plain files and did not come: pipe. The original folder \
         stays on the other machine."
    );
    let many = LeftOut { other: (0..25).map(|n| n.to_string()).collect(), ..LeftOut::default() };
    assert!(many.notice(at).unwrap().contains(" 19 and 5 more. The original"));
}

/// A Mac's tar packs a file's access rules and attributes as `._NAME`, and sets them again.
#[test]
fn a_macs_rules_for_a_file_stay_out() {
    use Of::{File, Hard, Link, Odd};
    let (names, left) = kept(&[
        ("./._.", File("rules")),
        ("./._in", File("rules")),
        ("./in/._f", File("rules")),
        ("./in/f", File("x")),
        ("./in/._l", Link("f")),
        ("./in/._h", Hard("in/f")),
        ("./._d", Odd(EntryType::Continuous)),
        ("./._e", Odd(EntryType::new(b'Z'))),
    ]);
    assert_eq!(names, ["in/f"]);
    assert_eq!(left, LeftOut::default(), "they are no files of the person");
}

/// So that the unpacking writes no file through one, whatever names the disk reads as the same.
#[test]
fn the_links_of_a_pack_come_after_all_files() {
    use Of::{File, Link};
    let (names, _) =
        kept(&[("a", Link("b")), ("b/one", File("x")), ("b/c", Link("one")), ("b/two", File("x"))]);
    assert_eq!(names, ["b/one", "b/two", "a", "b/c"]);
}

/// The names of a pack are kept while it is read: a few MiB of it could stand for all the memory.
#[test]
fn a_pack_of_endless_names_is_refused() {
    let pack = |paths: &mut dyn Iterator<Item = String>| {
        let mut out = tar::Builder::new(GzEncoder::new(Vec::new(), Compression::fast()));
        for path in paths {
            let mut header = tar::Header::new_gnu();
            header.set_size(0);
            header.set_mode(0o644);
            out.append_data(&mut header, path, std::io::empty()).unwrap();
        }
        out.into_inner().unwrap().finish().unwrap()
    };
    let why = |pack: &[u8]| format!("{:#}", clean(pack, 1 << 30).unwrap_err());
    let long = why(&pack(&mut std::iter::once("a/".repeat(2048) + "f")));
    assert!(long.contains("more than 4096 bytes"), "{long}");
    let deep = "refs/".repeat(800);
    let many = why(&pack(&mut (0..100).map(|n| format!("{deep}{n}"))));
    assert!(many.contains("too deep"), "{many}");
    assert!(clean(&pack(&mut (0..100).map(|n| format!("a/b/c/{n}"))), 1 << 30).is_ok());
}
