use super::*;

#[test]
fn the_date_is_utc_iso() {
    assert_eq!(iso_utc(0), "1970-01-01T00:00:00Z");
    assert_eq!(iso_utc(951_782_400), "2000-02-29T00:00:00Z");
    assert_eq!(iso_utc(1_709_164_800), "2024-02-29T00:00:00Z");
    assert_eq!(iso_utc(1_795_420_224), "2026-11-23T07:50:24Z");
    // 9999-12-31T23:59:59Z (upper bound of fast 4-digit ASCII path)
    assert_eq!(iso_utc(253_402_300_799), "9999-12-31T23:59:59Z");
    // 10000-01-01T00:00:00Z (5-digit year fallback)
    assert_eq!(iso_utc(253_402_300_800), "10000-01-01T00:00:00Z");
}
