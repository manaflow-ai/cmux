use super::*;

#[cfg(unix)]
#[test]
fn send_input_id_survives_the_creating_terminal_flush() {
    use crate::mux::creating_input::TerminalInputTarget;
    let (mux, surface, mut host) = super::hosted::hosted_typing_surface("input-id-creating", true);
    let terminal_id = surface.terminal_host_identity().unwrap().terminal_id;
    let generation = mux.begin_creating_input(&terminal_id, 7).unwrap();
    let notice: crate::mux::creating_input::UnclaimedNotice =
        std::sync::Arc::new(|_, _, _| panic!("queued input was returned"));
    let send = |client, bytes: &[u8], id| {
        mux.write_terminal_input_with_id(
            &terminal_id,
            client,
            bytes,
            false,
            Some(id),
            notice.clone(),
        )
        .unwrap()
    };
    assert_eq!(send(7, b"a", "phone:1"), TerminalInputTarget::Queued);
    assert_eq!(send(8, b"a", "phone:1"), TerminalInputTarget::Duplicate);
    assert_eq!(send(8, b"b", "phone:2"), TerminalInputTarget::Queued);
    mux.insert_surface_runtime_for_test(surface.clone());
    mux.finish_creating_input(&terminal_id, generation, None);
    assert_eq!(send(9, b"a", "phone:1"), TerminalInputTarget::Duplicate);
    assert_eq!(send(9, b"c", "phone:3"), TerminalInputTarget::Written);
    host.set_read_timeout(Some(std::time::Duration::from_millis(100))).unwrap();
    let mut payloads = Vec::new();
    while let Ok(Some(frame)) = crate::terminal_host_protocol::read_frame(
        &mut host,
        crate::terminal_host_protocol::MAX_FRAME_PAYLOAD,
    ) {
        if frame.kind == MessageKind::Input {
            payloads.push(frame.payload);
        }
    }
    assert_eq!(payloads, vec![b"a".to_vec(), b"b".to_vec(), b"c".to_vec()]);
}
