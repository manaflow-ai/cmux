use super::*;

/// Move to Cloud of the owner's chat onto their own Cloud VM: every turn there failed
/// `remote chain refused: the sandbox canary shows no sandbox ... remote sandbox keeper:
/// /home/cmux/work/plain-... is on non-local filesystem fuse.cmux`. The import cleared the VM
/// boundary, so the moved chat ran under bwrap, which refuses the move's projected folder. The
/// guard the machine's cmux daemon builds for the owner's move now carries `vmBoundary`; it is
/// kept with the receive and read back for the finish.
#[tokio::test]
async fn the_owners_move_guard_keeps_the_vm_boundary_through_the_receive() {
    let Some(home) = dirs::home_dir() else { return };
    let work = home.join(format!("acpmux-guard-vmb-{}", uuid::Uuid::now_v7()));
    std::fs::create_dir_all(&work).unwrap();
    let root = work.to_string_lossy().into_owned();
    let at = Guard::parse(&json!({"control": "peer", "roots": [root], "vmBoundary": true})).await;
    let plain = Guard::parse(&json!({"control": "peer", "roots": [root]})).await;
    let off = Guard::parse(&json!({"control": "peer", "roots": [root], "vmBoundary": false})).await;
    let web = Guard::parse(&json!({"control": "web", "roots": [root], "vmBoundary": true})).await;
    let word =
        Guard::parse(&json!({"control": "peer", "roots": [root], "vmBoundary": "yes"})).await;
    let receive = work.join("receive");
    std::fs::create_dir_all(&receive).unwrap();
    let at = at.unwrap();
    at.store(&receive).unwrap();
    let back = Guard::stored(&receive).unwrap().unwrap();
    std::fs::remove_dir_all(&work).unwrap();
    assert!(at.vm_boundary && back.vm_boundary && !back.owner);
    assert!(!plain.unwrap().vm_boundary && !off.unwrap().vm_boundary);
    assert!(web.err().unwrap().message.contains("vmBoundary needs control \"peer\""));
    assert!(word.err().unwrap().message.contains("vmBoundary must be a boolean"));
}

/// The import takes the boundary only from such a guard, and only where this machine takes it
/// (Linux, `vmHost` not off): never on a Mac, never from an unguarded receive or a plain guard.
#[test]
fn a_moved_chat_lands_at_the_vm_boundary_only_from_its_guard_on_a_boundary_machine() {
    let guard = |vm_boundary| Guard {
        control: Control::Peer,
        roots: Vec::new(),
        owner: false,
        vm_boundary,
    };
    let (at, plain) = (guard(true), guard(false));
    assert!(Hub::moved_to_vm_boundary(Some(&at), true));
    assert!(!Hub::moved_to_vm_boundary(Some(&at), false));
    assert!(!Hub::moved_to_vm_boundary(Some(&plain), true));
    assert!(!Hub::moved_to_vm_boundary(None, true));
}
