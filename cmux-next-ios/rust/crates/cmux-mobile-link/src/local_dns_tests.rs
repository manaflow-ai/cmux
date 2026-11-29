use super::*;

fn put_name(out: &mut Vec<u8>, name: &str) {
    for label in name.split('.') {
        out.push(label.len() as u8);
        out.extend_from_slice(label.as_bytes());
    }
    out.push(0);
}

fn record(out: &mut Vec<u8>, owner: &[u8], kind: u16, rdata: &[u8]) {
    out.extend_from_slice(owner);
    out.extend_from_slice(&kind.to_be_bytes());
    out.extend_from_slice(&[0x80, 1, 0, 0, 0, 10]);
    out.extend_from_slice(&(rdata.len() as u16).to_be_bytes());
    out.extend_from_slice(rdata);
}

/// A reply as mdns-sd's legacy unicast sends it: the question echoed, the
/// PTR answer, SRV/TXT/A/AAAA additionals, names compressed.
fn reply() -> Vec<u8> {
    let mut p = vec![0x12, 0x34, 0x84, 0, 0, 1, 0, 1, 0, 0, 0, 4];
    let service_at = p.len() as u16;
    put_name(&mut p, "_cmux-link._tcp.local");
    p.extend_from_slice(&[0, 12, 0, 1]);
    let pointer = |at: u16| [0xc0 | (at >> 8) as u8, at as u8];
    // PTR: _cmux-link._tcp.local -> cmux-abc._cmux-link._tcp.local
    let instance_at = p.len() as u16 + 12;
    let mut rdata = vec![8];
    rdata.extend_from_slice(b"cmux-abc");
    rdata.extend_from_slice(&pointer(service_at));
    record(&mut p, &pointer(service_at), TYPE_PTR, &rdata);
    // SRV: port 7420, target cmux-abc.local
    let mut srv = vec![0, 0, 0, 0, 0x1c, 0xfc];
    put_name(&mut srv, "cmux-abc.local");
    record(&mut p, &pointer(instance_at), TYPE_SRV, &srv);
    let mut txt = Vec::new();
    for entry in ["id=mac-1", "v=1", "k=00ff"] {
        txt.push(entry.len() as u8);
        txt.extend_from_slice(entry.as_bytes());
    }
    record(&mut p, &pointer(instance_at), TYPE_TXT, &txt);
    let mut host = Vec::new();
    put_name(&mut host, "cmux-abc.local");
    record(&mut p, &host, TYPE_A, &[192, 168, 11, 10]);
    let v6: Ipv6Addr = "fe80::1".parse().unwrap();
    record(&mut p, &host, TYPE_AAAA, &v6.octets());
    p
}

#[test]
fn reads_a_unicast_reply_in_full() {
    let found = parse(&reply());
    assert_eq!(found.len(), 1);
    let found = &found[0];
    assert_eq!(found.instance, "cmux-abc._cmux-link._tcp.local");
    assert_eq!(found.port, 7420);
    assert_eq!(found.txt[0], ("id".to_owned(), "mac-1".to_owned()));
    assert_eq!(found.addresses, vec![IpAddr::from([192, 168, 11, 10]), "fe80::1".parse::<IpAddr>().unwrap()]);
}

#[test]
fn query_is_one_ptr_question() {
    let q = query(7);
    assert_eq!(&q[..6], &[0, 7, 0, 0, 0, 1]);
    assert_eq!(name(&q, 12).unwrap().0, "_cmux-link._tcp.local");
    // Our own query is not a reply.
    assert!(parse(&q).is_empty());
}

#[test]
fn qu_questions_are_told_apart() {
    assert!(asks_unicast(&query_with(0, true)));
    assert!(!asks_unicast(&query_with(0, false)));
    // A reply is not a question, nor is a QU question for another type.
    let mut reply = query_with(0, true);
    reply[2] = 0x84;
    assert!(!asks_unicast(&reply));
    let mut other = vec![0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0];
    super::put_name(&mut other, "_airplay._tcp.local");
    other.extend_from_slice(&[0, 12, 0x80, 1]);
    assert!(!asks_unicast(&other));
    for cut in 0..query_with(0, true).len() {
        assert!(!asks_unicast(&query_with(0, true)[..cut]));
    }
}

#[test]
fn our_answer_reads_back_in_full() {
    let txt = vec![("id".to_owned(), "mac-1".to_owned()), ("v".to_owned(), "1".to_owned())];
    let addresses = vec![IpAddr::from([192, 168, 1, 4]), "fe80::2".parse().unwrap()];
    let packet = answer("cmux-mac1", "cmux-mac1.local", 7420, &txt, &addresses);
    let found = parse(&packet);
    assert_eq!(
        found,
        vec![Found { instance: "cmux-mac1._cmux-link._tcp.local".into(), txt, port: 7420, addresses }]
    );
    // A response, id 0, no question: what RFC 6762 §6 asks of a unicast
    // reply to a QU question from port 5353.
    assert_eq!(&packet[..6], &[0, 0, 0x84, 0, 0, 0]);
}

#[test]
fn malformed_packets_yield_nothing() {
    let good = reply();
    for cut in 0..good.len() {
        let _ = parse(&good[..cut]);
    }
    // A pointer to itself.
    let mut looped = vec![0, 0, 0x84, 0, 0, 1, 0, 0, 0, 0, 0, 0];
    looped.extend_from_slice(&[0xc0, 12, 0, 12, 0, 1]);
    assert!(parse(&looped).is_empty());
}
