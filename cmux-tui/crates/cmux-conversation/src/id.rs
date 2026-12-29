//! Pure formatting helpers for owner-assigned ids and timestamps. The host
//! supplies the clock reading and the random bytes.

const CROCKFORD: &[u8; 32] = b"0123456789ABCDEFGHJKMNPQRSTVWXYZ";

/// `<prefix><26 Crockford base32 chars>`: a 48-bit millisecond time followed
/// by 80 random bits (the ULID layout), so ids sort by creation time.
pub fn encode_id(prefix: &str, unix_ms: u64, random: [u8; 10]) -> String {
    let mut value = u128::from(unix_ms & 0xFFFF_FFFF_FFFF) << 80;
    for (index, byte) in random.iter().enumerate() {
        value |= u128::from(*byte) << 8usize.saturating_mul(9usize.saturating_sub(index));
    }
    let mut id = String::with_capacity(prefix.len().saturating_add(26));
    id.push_str(prefix);
    for index in 0..26usize {
        let shift = 5usize.saturating_mul(25usize.saturating_sub(index));
        let digit = ((value >> shift) & 31) as usize;
        if let Some(&ch) = CROCKFORD.get(digit) {
            id.push(char::from(ch));
        }
    }
    id
}

#[inline]
const fn ascii_digit(v: u64) -> u8 {
    b'0'.saturating_add((v % 10) as u8)
}

/// RFC 3339 UTC with milliseconds, for example `2026-10-01T12:34:56.789Z`.
/// The fixed width makes lexicographic order equal time order.
pub fn format_rfc3339_millis(unix_ms: u64) -> String {
    let millis = unix_ms % 1000;
    let seconds = unix_ms / 1000;
    let days = seconds / 86_400;
    let second_of_day = seconds % 86_400;
    let (year, month, day) = civil_from_days(days);
    let hour = second_of_day / 3600;
    let minute = (second_of_day % 3600) / 60;
    let second = second_of_day % 60;
    if year <= 9999 {
        let buf = [
            ascii_digit(year / 1000),
            ascii_digit(year / 100),
            ascii_digit(year / 10),
            ascii_digit(year),
            b'-',
            ascii_digit(month / 10),
            ascii_digit(month),
            b'-',
            ascii_digit(day / 10),
            ascii_digit(day),
            b'T',
            ascii_digit(hour / 10),
            ascii_digit(hour),
            b':',
            ascii_digit(minute / 10),
            ascii_digit(minute),
            b':',
            ascii_digit(second / 10),
            ascii_digit(second),
            b'.',
            ascii_digit(millis / 100),
            ascii_digit(millis / 10),
            ascii_digit(millis),
            b'Z',
        ];
        return std::str::from_utf8(&buf).unwrap_or_default().to_owned();
    }
    format!("{year:04}-{month:02}-{day:02}T{hour:02}:{minute:02}:{second:02}.{millis:03}Z")
}

/// Days since 1970-01-01 to a proleptic Gregorian date (Howard Hinnant's
/// `civil_from_days`, restricted to non-negative day counts).
fn civil_from_days(days: u64) -> (u64, u64, u64) {
    let z = days.saturating_add(719_468);
    let era = z / 146_097;
    let day_of_era = z % 146_097;
    let year_of_era = day_of_era
        .saturating_sub(day_of_era / 1460)
        .saturating_add(day_of_era / 36_524)
        .saturating_sub(day_of_era / 146_096)
        / 365;
    let day_of_year = day_of_era.saturating_sub(
        365u64
            .saturating_mul(year_of_era)
            .saturating_add(year_of_era / 4)
            .saturating_sub(year_of_era / 100),
    );
    let month_index = 5u64.saturating_mul(day_of_year).saturating_add(2) / 153;
    let day = day_of_year
        .saturating_sub(153u64.saturating_mul(month_index).saturating_add(2) / 5)
        .saturating_add(1);
    let month = if month_index < 10 {
        month_index.saturating_add(3)
    } else {
        month_index.saturating_sub(9)
    };
    let year =
        year_of_era.saturating_add(era.saturating_mul(400)).saturating_add(u64::from(month <= 2));
    (year, month, day)
}
