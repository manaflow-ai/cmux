use super::*;

#[test]
fn server_pairing_key_protection_roundtrips_and_refuses_another_protection_kind() {
    let plaintext = b"owned fixture private material";
    let (kind, bytes) = seal(plaintext).unwrap();
    assert!(supported(kind));
    assert_eq!(open(kind, &bytes).unwrap(), plaintext);
    assert!(open("unknown-protection", &bytes).is_err());
    assert!(!supported("unknown-protection"));
    assert!(!supported(""));
    #[cfg(windows)]
    {
        assert_eq!(kind, "windows-dpapi-user-v1");
        assert_ne!(bytes, plaintext);
        assert!(!supported("posix-private-file-v1"));
        assert!(open("posix-private-file-v1", plaintext).is_err());
        assert!(open(kind, plaintext).is_err());
        let mut tampered = bytes.clone();
        tampered[0] ^= 0xff;
        assert!(open(kind, &tampered).is_err());
    }
    #[cfg(not(windows))]
    {
        assert_eq!(kind, "posix-private-file-v1");
        assert!(!supported("windows-dpapi-user-v1"));
        assert!(open("windows-dpapi-user-v1", plaintext).is_err());
    }
}
