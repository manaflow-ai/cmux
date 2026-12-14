use std::cell::RefCell;
use std::path::Path;

use serde_json::json;

use super::super::tests::{copy_of, ledger_in, scratch};

/// `place` decides the copy's folder before the copy runs, so the App can open the chat's tab
/// there beside it: asked again it answers the same folder, the copy pushes into it, and once the
/// copy finished it answers that copy's folder as finished.
#[test]
fn a_placed_folder_is_where_the_copy_goes() {
    let dir = scratch();
    let path = ledger_in(dir.path());
    let copy = copy_of("/Users/me/src/paint", "app");
    let placed = copy.place(&path);
    assert_eq!(placed["ok"], json!(true), "{placed}");
    assert_eq!(placed["finished"], json!(false));
    let folder = placed["folder"].as_str().unwrap().to_owned();
    assert!(folder.starts_with("/home/cmux/work/chats/"), "{folder}");
    assert_eq!(placed["chat"], json!(format!("{folder}/app")));
    assert_eq!(copy.place(&path)["folder"], placed["folder"], "a second ask moved the folder");
    let seen = RefCell::new(Vec::new());
    let push = |_: &Path, _: &Path, remote: &str| {
        seen.borrow_mut().push(remote.to_string());
        Ok(json!({}))
    };
    let copied = copy.run(&path, &push);
    assert_eq!(copied["folder"], placed["folder"], "{copied}");
    assert_eq!(*seen.borrow(), std::slice::from_ref(&folder));
    let after = copy.place(&path);
    assert_eq!((after["finished"].clone(), after["folder"].clone()), (json!(true), json!(folder)));
}
