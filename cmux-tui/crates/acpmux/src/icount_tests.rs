#[test]
fn every_server_answers_its_connect() {
    // Five servers, two answers each, each well past an empty reply.
    assert!(super::mcp_connect() > 5 * 2 * 100);
}

#[test]
fn a_session_list_has_every_row() -> anyhow::Result<()> {
    let list = super::SessionList::new(3)?;
    let first = list.list();
    assert!(first > 3 * 100, "{first} bytes");
    assert_eq!(list.list(), first, "a second read of an unchanged hub reads the same");
    Ok(())
}
