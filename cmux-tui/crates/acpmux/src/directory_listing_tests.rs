use super::*;

fn folder(names: &[(&str, bool)]) -> tempfile::TempDir {
    let dir = tempfile::tempdir().unwrap();
    for (name, is_dir) in names {
        let path = dir.path().join(name);
        if *is_dir {
            std::fs::create_dir(&path).unwrap();
        } else {
            std::fs::write(&path, b"x").unwrap();
        }
    }
    dir
}

fn names(page: &Page) -> Vec<&str> {
    page.entries.iter().map(|e| e.name.as_str()).collect()
}

#[test]
fn folders_first_in_natural_case_insensitive_order() {
    let dir = folder(&[
        ("b10", true),
        ("B2", true),
        ("a", true),
        ("z.txt", false),
        ("A.md", false),
        ("file 10", false),
        ("file 2", false),
    ]);
    let all = Options { hidden: false, files: true };
    let page = page(dir.path(), all, 0, 100).unwrap();
    assert_eq!(names(&page), ["a", "B2", "b10", "A.md", "file 2", "file 10", "z.txt"]);
    assert_eq!(page.total, 7);
    assert_eq!(page.next, None);
    assert!(page.entries[0].dir && !page.entries[3].dir);
}

#[test]
fn only_folders_unless_files_are_asked_for() {
    let dir = folder(&[("src", true), ("Cargo.toml", false)]);
    let page = page(dir.path(), Options::default(), 0, 100).unwrap();
    assert_eq!(names(&page), ["src"]);
}

#[test]
fn hidden_names_only_when_asked() {
    let dir = folder(&[(".git", true), (".env", false), ("src", true)]);
    let shown = page(dir.path(), Options::default(), 0, 100).unwrap();
    assert_eq!(names(&shown), ["src"]);
    let all = page(dir.path(), Options { hidden: true, files: true }, 0, 100).unwrap();
    assert_eq!(names(&all), [".git", "src", ".env"]);
    assert!(all.entries[0].hidden && !all.entries[1].hidden);
}

#[test]
fn pages_cover_the_folder_once_in_order() {
    let list: Vec<(String, bool)> = (0..25).map(|i| (format!("d{i}"), true)).collect();
    let refs: Vec<(&str, bool)> = list.iter().map(|(n, d)| (n.as_str(), *d)).collect();
    let dir = folder(&refs);
    let mut seen = Vec::new();
    let mut offset = 0;
    loop {
        let p = page(dir.path(), Options::default(), offset, 10).unwrap();
        assert_eq!(p.total, 25);
        seen.extend(p.entries.iter().map(|e| e.name.clone()));
        match p.next {
            Some(next) => offset = parse_cursor(&cursor_text(next)).unwrap(),
            None => break,
        }
    }
    let want: Vec<String> = (0..25).map(|i| format!("d{i}")).collect();
    assert_eq!(seen, want);
    // A cursor past the end is an empty last page.
    let past = page(dir.path(), Options::default(), 99, 10).unwrap();
    assert!(past.entries.is_empty() && past.next.is_none());
}

#[test]
fn a_limit_is_clamped() {
    let dir = folder(&[("a", true), ("b", true)]);
    let p = page(dir.path(), Options::default(), 0, 0).unwrap();
    assert_eq!(names(&p), ["a"]);
    assert_eq!(p.next, Some(1));
}

#[cfg(unix)]
#[test]
fn a_symlink_to_a_folder_is_a_folder() {
    let dir = folder(&[("real", true), ("note", false)]);
    std::os::unix::fs::symlink(dir.path().join("real"), dir.path().join("link")).unwrap();
    std::os::unix::fs::symlink(dir.path().join("note"), dir.path().join("note-link")).unwrap();
    let p = page(dir.path(), Options { hidden: false, files: true }, 0, 100).unwrap();
    assert_eq!(names(&p), ["link", "real", "note", "note-link"]);
}

#[cfg(unix)]
#[test]
fn the_root_folder_lists() {
    let p = page(Path::new("/"), Options::default(), 0, MAX_LIMIT).unwrap();
    assert!(p.total > 0);
    assert!(p.entries.iter().all(|e| e.dir && e.path.parent() == Some(Path::new("/"))));
}

#[test]
fn cursors_round_trip_and_refuse_garbage() {
    assert_eq!(parse_cursor(&cursor_text(42)), Some(42));
    assert_eq!(parse_cursor("42"), None);
    assert_eq!(parse_cursor("ox"), None);
}
