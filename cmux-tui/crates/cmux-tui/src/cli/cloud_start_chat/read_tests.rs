use super::*;

/// `cmux chat read SESSION` of a chat on a Cloud VM reads its records there (one exec of `acp tail`, no
/// attach) and answers `cmux chat read`'s page: the prompt and the reply as items.
#[test]
fn a_vm_chats_read_is_its_transcript_from_the_machine() {
    let records = [
        json!({"seq": 1, "at": 1_000, "dir": "mux", "kind": "user_message", "msg": {"text": "hi"}}),
        json!({"seq": 2, "at": 1_100, "dir": "in", "kind": "update",
               "msg": {"method": "session/update",
                       "params": {"update": {"sessionUpdate": "agent_message_chunk",
                                             "content": {"type": "text", "text": "hello"}}}}}),
        json!({"seq": 3, "at": 1_200, "dir": "mux", "kind": "turn_result", "msg": {"status": "completed"}}),
    ];
    let lines: Vec<String> = records.iter().map(Value::to_string).collect();
    let reply = || exec_out(&format!("@@events\n{}\n@@exit 0\n", lines.join("\n")));
    let mut fake = Fake::new(vec![reply()]);
    let Outcome::Done(page) = read_on(&mut fake, "vm-1", "s-1", ReadFrom::After(0), 50) else {
        panic!("{:?}", fake.ran)
    };
    assert_eq!(fake.ran.len(), 1, "{:?}", fake.ran);
    let script = fake.ran[0].last().cloned().unwrap_or_default();
    assert!(fake.ran[0].iter().any(|word| word.contains("acp tail s-1 --last 2000")), "{script}");
    assert_eq!(page["machine_id"], "vm-1");
    assert_eq!(page["chat"], "s-1");
    let items = page["items"].as_array().cloned().unwrap_or_default();
    let texts: Vec<&str> = items.iter().filter_map(|item| item["text"].as_str()).collect();
    assert!(texts.contains(&"hi") && texts.contains(&"hello"), "{page}");

    let mut fake = Fake::new(vec![reply()]);
    let Outcome::Done(tail) = read_on(&mut fake, "vm-1", "s-1", ReadFrom::Tail, 2) else {
        panic!("{:?}", fake.ran)
    };
    assert_eq!(tail["items"], json!([items[1], items[2]]));
    assert_eq!(tail["older_not_read"], true);
    assert_eq!(tail["has_more"], false);
}

/// A chat the machine cannot read is `chat.read_failed` naming the VM, not an empty page.
#[test]
fn a_vm_chat_the_machine_cannot_read_is_an_error() {
    let mut fake = Fake::new(vec![exec_out("@@events\nno session s-9\n@@exit 1\n")]);
    let Outcome::Failed { error, exit } = read_on(&mut fake, "vm-1", "s-9", ReadFrom::After(0), 50)
    else {
        panic!()
    };
    assert_eq!(exit, 1);
    assert_eq!(error["code"], "chat.read_failed");
    assert!(error["message"].as_str().unwrap_or_default().contains("vm:vm-1"), "{error}");
}
