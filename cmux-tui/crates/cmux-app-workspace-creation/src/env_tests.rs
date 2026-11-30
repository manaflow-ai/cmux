use super::*;

#[test]
fn uuid_form_dashes_32_hex() {
    assert_eq!(
        uuid_form("0123456789abcdef0123456789abcdef"),
        "01234567-89AB-CDEF-0123-456789ABCDEF"
    );
    assert_eq!(
        uuid_form("01234567-89ab-cdef-0123-456789abcdef"),
        "01234567-89AB-CDEF-0123-456789ABCDEF"
    );
    assert_eq!(uuid_form("ws-1"), "ws-1");
    assert_eq!(uuid_form("0123456789abcdef0123456789abcdeg"), "0123456789abcdef0123456789abcdeg");
    assert_eq!(uuid_form(""), "");
}
