use super::*;

fn authority() -> TicketAuthority {
    TicketAuthority::hmac(vec![7; 32]).unwrap()
}

#[test]
fn a_minted_ticket_verifies_to_its_session() {
    let t = authority().issue("sess-1", unix_now().unwrap() + 60).unwrap();
    assert_eq!(authority().verify(t.as_bytes()).unwrap(), b"sess-1");
}

#[test]
fn tampered_expired_and_foreign_tickets_fail() {
    let a = authority();
    let now = unix_now().unwrap();
    let t = a.issue("sess-1", now + 60).unwrap();
    let forged = t.replacen("sess-1", "sess-2", 1);
    assert_eq!(a.verify(forged.as_bytes()), Err(TicketError::BadSignature));
    let old = a.issue("sess-1", now - 1).unwrap();
    assert_eq!(a.verify(old.as_bytes()), Err(TicketError::Expired));
    let other = TicketAuthority::hmac(vec![8; 32]).unwrap();
    assert_eq!(other.verify(t.as_bytes()), Err(TicketError::BadSignature));
    assert_eq!(a.verify(b""), Err(TicketError::Malformed));
    assert_eq!(a.verify(b"hop1.x"), Err(TicketError::Malformed));
    assert!(TicketAuthority::hmac(vec![1; 8]).is_err());
}

#[test]
fn open_mode_takes_any_ticket_as_its_session() {
    assert_eq!(TicketAuthority::open().verify(b"lab").unwrap(), b"lab");
    assert!(TicketAuthority::open().verify(&[0; 600]).is_err());
}

#[test]
fn oversized_and_malformed_signatures_preserve_exact_errors() -> Result<(), String> {
    let a = TicketAuthority::hmac(vec![7; 32]).map_err(|e| e.to_string())?;
    let now = unix_now().map_err(|e| e.to_string())?;
    let exp = now + 60;
    // Valid base64url encoding >32 bytes must still report BadSignature, not Malformed.
    let long_sig = "A".repeat(86);
    let oversized_valid = format!("hop1.sess-1.{exp}.{long_sig}");
    if a.verify(oversized_valid.as_bytes()) != Err(TicketError::BadSignature) {
        return Err("expected BadSignature for oversized valid base64".to_owned());
    }
    // Invalid base64 >43 chars must report Malformed.
    let bad_b64 = format!("hop1.sess-1.{exp}.{}", "!".repeat(60));
    if a.verify(bad_b64.as_bytes()) != Err(TicketError::Malformed) {
        return Err("expected Malformed for oversized invalid base64".to_owned());
    }
    // Multiple issues and verifies with the same pre-keyed authority all succeed.
    for i in 0..8_u32 {
        let sess = format!("sess-{i}");
        let issued = a.issue(&sess, exp).map_err(|e| e.to_string())?;
        let verified = a.verify(issued.as_bytes()).map_err(|e| e.to_string())?;
        if verified != sess.as_bytes() {
            return Err(format!("session mismatch for {sess}"));
        }
    }
    Ok(())
}
