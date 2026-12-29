//! Crockford base32 (<https://www.crockford.com/base32.html>), no check symbol.

/// The 32 symbols: digits, then letters without I, L, O and U.
pub const ALPHABET: &[u8; 32] = b"0123456789ABCDEFGHJKMNPQRSTVWXYZ";

const INVALID: u8 = 0xff;

const DECODE_LUT: [u8; 128] = [
    0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 10, 11, 12, 13, 14, 15,
    16, 17, 1, 18, 19, 1, 20, 21, 0, 22, 23, 24, 25, 26, 0xff, 27, 28, 29, 30, 31, 0xff, 0xff,
    0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    0xff, 0xff, 0xff,
];

/// Value of an uppercase symbol, with the decode aliases `O` = 0 and
/// `I`, `L` = 1. Lowercase input must be uppercased by the caller.
pub fn decode_symbol(c: char) -> Option<u8> {
    let code = u32::from(c);
    let idx = usize::try_from(code).ok()?;
    let value = DECODE_LUT.get(idx).copied()?;
    (value != INVALID).then_some(value)
}

/// Writes the first `out.len()` symbols of `bytes`, 5 bits each, most
/// significant bit first, into `out`. Panics when `bytes` holds fewer than
/// `5 * out.len()` bits.
pub(crate) fn encode_bits_into(bytes: &[u8], out: &mut [u8]) {
    assert!(bytes.len() * 8 >= out.len() * 5, "not enough input bits");
    for (i, slot) in out.iter_mut().enumerate() {
        let bit = i * 5;
        let (byte, shift) = (bit / 8, bit % 8);
        let hi = u16::from(bytes.get(byte).copied().unwrap_or(0)) << 8;
        let lo = bytes.get(byte + 1).copied().map_or(0, u16::from);
        let value = ((hi | lo) >> (11 - shift)) & 0x1f;
        *slot = ALPHABET.get(usize::from(value)).copied().unwrap_or(b'0');
    }
}

/// The first `symbols` symbols of `bytes`, 5 bits each, most significant
/// bit first. Panics when `bytes` holds fewer than `5 * symbols` bits.
pub fn encode_bits(bytes: &[u8], symbols: usize) -> String {
    assert!(bytes.len() * 8 >= symbols * 5, "not enough input bits");
    let mut out = String::with_capacity(symbols);
    for i in 0..symbols {
        let bit = i * 5;
        let (byte, shift) = (bit / 8, bit % 8);
        let hi = u16::from(bytes.get(byte).copied().unwrap_or(0)) << 8;
        let lo = bytes.get(byte + 1).copied().map_or(0, u16::from);
        let value = ((hi | lo) >> (11 - shift)) & 0x1f;
        out.push(char::from(ALPHABET.get(usize::from(value)).copied().unwrap_or(b'0')));
    }
    out
}
