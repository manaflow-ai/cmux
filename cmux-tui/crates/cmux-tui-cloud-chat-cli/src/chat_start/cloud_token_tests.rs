use std::path::PathBuf;

use super::*;

fn words(list: &[&str]) -> Vec<String> {
    list.iter().map(|w| (*w).to_owned()).collect()
}

fn split_of(list: &[&str]) -> Result<(Flags, Vec<String>), UsageError> {
    split(&words(list), super::super::TAKES_VALUE)
}

/// Both flags come out of a start's words, in either spelling; every other word stays in order.
#[test]
fn the_credential_flags_leave_the_start_words() {
    let (flags, kept) =
        split_of(&["--on", "cloud", "--cloud-token-file", "/run/t", "--json", "hi"]).unwrap();
    assert_eq!(flags, Flags { file: Some(PathBuf::from("/run/t")), stdin: false });
    assert_eq!(kept, words(&["--on", "cloud", "--json", "hi"]));
    let (flags, kept) = split_of(&["--cloud-token-file=/run/t", "--on", "auto"]).unwrap();
    assert_eq!(flags.file, Some(PathBuf::from("/run/t")));
    assert_eq!(kept, words(&["--on", "auto"]));
    let (flags, kept) = split_of(&["--cloud-token-stdin", "--on", "cloud", "-p", "x"]).unwrap();
    assert_eq!(flags, Flags { file: None, stdin: true });
    assert_eq!(kept, words(&["--on", "cloud", "-p", "x"]));
}

/// A flag's value, and anything after `--`, is the prompt's or that flag's, never a credential.
#[test]
fn a_value_or_the_prompt_is_never_read_as_a_credential_flag() {
    let (flags, kept) = split_of(&["--prompt", "--cloud-token-stdin"]).unwrap();
    assert_eq!(flags, Flags::default());
    assert_eq!(kept, words(&["--prompt", "--cloud-token-stdin"]));
    let (flags, kept) = split_of(&["--on", "cloud", "--", "--cloud-token-file"]).unwrap();
    assert_eq!(flags, Flags::default());
    assert_eq!(kept, words(&["--on", "cloud", "--", "--cloud-token-file"]));
}

/// One way, once, with a path: as `machine add` refuses two ways.
#[test]
fn the_credential_is_given_one_way_with_a_path() {
    let error = |list: &[&str]| split_of(list).unwrap_err().0;
    assert!(error(&["--cloud-token-file", "/a", "--cloud-token-stdin"]).contains("one way"));
    assert!(error(&["--cloud-token-file", "/a", "--cloud-token-file", "/b"]).contains("once"));
    assert!(error(&["--cloud-token-file"]).contains("needs a path"));
    assert!(error(&["--cloud-token-file="]).contains("needs a path"));
}

/// Only a chat start's flags are read, with `machine add`'s resolver; an unreadable file names its
/// path, never a token; another command, or a start with no flag, reads nothing.
#[test]
fn only_a_chat_start_reads_its_credential() {
    let never = |_: Option<PathBuf>, _: bool| -> Result<Option<String>, String> {
        panic!("read a credential for a command that names none")
    };
    assert_eq!(credential_for(&words(&["chat", "--on", "cloud", "hi"]), never), None);
    assert_eq!(
        credential_for(&words(&["machine", "add", "--cloud-token-file", "/t"]), never),
        None
    );
    assert_eq!(
        credential_for(&words(&["chat", "send", "S", "--cloud-token-file", "/t"]), never),
        None
    );
    let read = |file: Option<PathBuf>, stdin: bool| {
        assert_eq!((file, stdin), (Some(PathBuf::from("/t")), false));
        Ok(Some("tok".to_owned()))
    };
    let args = words(&["--json", "chat", "--on", "cloud", "--cloud-token-file", "/t", "hi"]);
    assert_eq!(credential_for(&args, read), Some(Ok("tok".to_owned())));
    let args = words(&["chat", "new", "--cloud-token-stdin", "--on", "auto"]);
    let read = |file: Option<PathBuf>, stdin: bool| {
        assert_eq!((file, stdin), (None, true));
        Ok(Some("tok".to_owned()))
    };
    assert_eq!(credential_for(&args, read), Some(Ok("tok".to_owned())));
    let failed = |_: Option<PathBuf>, _: bool| {
        Err("the --cloud-token-file could not be read (NotFound)".to_owned())
    };
    let args = words(&["chat", "--cloud-token-file", "/missing/t"]);
    let error = credential_for(&args, failed).unwrap().unwrap_err();
    assert!(error.ends_with(": /missing/t"), "{error}");
}

/// The resolver itself: `machine add`'s, which trims the file and refuses an empty one.
#[test]
fn the_file_is_read_by_machine_adds_resolver() {
    let dir = std::env::temp_dir().join(format!("chat-cloud-token-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let path = dir.join("token");
    std::fs::write(&path, "  tok-secret\n").unwrap();
    let args = vec!["chat".to_owned(), "--cloud-token-file".to_owned(), path.display().to_string()];
    assert_eq!(
        credential_for(&args, read_with_machine_add_resolver),
        Some(Ok("tok-secret".into()))
    );
    std::fs::write(&path, "\n").unwrap();
    let error = credential_for(&args, read_with_machine_add_resolver).unwrap().unwrap_err();
    assert!(error.contains("empty") && !error.contains("tok-secret"), "{error}");
    std::fs::remove_file(&path).unwrap();
    std::fs::remove_dir(&dir).unwrap();
}

/// Without host hooks installed (the startup path before CLI dispatch), `--cloud-token-stdin`
/// still reads and trims the credential from stdin instead of returning `None`.
#[test]
fn stdin_token_is_read_by_standalone_resolver_before_hooks() {
    let args = words(&["chat", "--cloud-token-stdin", "--on", "cloud", "hi"]);
    let mut input = std::io::Cursor::new(b"  tok-from-stdin \n".as_slice());
    assert_eq!(
        credential_for(&args, |file, stdin| {
            crate::host::read_device_credential_from(file, stdin, &mut input)
        }),
        Some(Ok("tok-from-stdin".into()))
    );
    let mut empty = std::io::Cursor::new(b"   \n".as_slice());
    let err = credential_for(&args, |file, stdin| {
        crate::host::read_device_credential_from(file, stdin, &mut empty)
    })
    .unwrap()
    .unwrap_err();
    assert!(err.contains("empty"), "{err}");
}
