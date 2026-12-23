//! French: Apple's "French" layout (`com.apple.keylayout.French`, ISO, AZERTY): A/Q, Z/W and M
//! move, the digits need Shift, @ is Option and # Option-Shift on the key left of Return. Read from
//! macOS with UCKeyTranslate (2026-12-18); iOS uses the same layout for a hardware keyboard. Each
//! row is a key by HID usage, its comment the key's U.S. label (where it sits), then what it types
//! plain, with Shift, with Option, with Option-Shift. Without the two unmeasured ISO keys, < and >
//! are left out; @ and # keep their Option chords.

use super::{Dead, Key, OPTION, SHIFT};

/// What each key types plain, with Shift, with Option, with Option-Shift.
pub const KEYS: &[Key] = &[
    Key(0x04, ['q', 'Q', '‡', 'Ω']),           // A
    Key(0x05, ['b', 'B', 'ß', '∫']),           // B
    Key(0x06, ['c', 'C', '©', '¢']),           // C
    Key(0x07, ['d', 'D', '∂', '∆']),           // D
    Key(0x08, ['e', 'E', 'ê', 'Ê']),           // E
    Key(0x09, ['f', 'F', 'ƒ', '·']),           // F
    Key(0x0A, ['g', 'G', 'ﬁ', 'ﬂ']),           // G
    Key(0x0B, ['h', 'H', 'Ì', 'Î']),           // H
    Key(0x0C, ['i', 'I', 'î', 'ï']),           // I
    Key(0x0D, ['j', 'J', 'Ï', 'Í']),           // J
    Key(0x0E, ['k', 'K', 'È', 'Ë']),           // K
    Key(0x0F, ['l', 'L', '¬', '|']),           // L
    Key(0x10, [',', '?', '∞', '¿']),           // M
    Key(0x11, ['n', 'N', '\0', 'ı']),          // N
    Key(0x12, ['o', 'O', 'œ', 'Œ']),           // O
    Key(0x13, ['p', 'P', 'π', '∏']),           // P
    Key(0x14, ['a', 'A', 'æ', 'Æ']),           // Q
    Key(0x15, ['r', 'R', '®', '‚']),           // R
    Key(0x16, ['s', 'S', 'Ò', '∑']),           // S
    Key(0x17, ['t', 'T', '†', '™']),           // T
    Key(0x18, ['u', 'U', 'º', 'ª']),           // U
    Key(0x19, ['v', 'V', '◊', '√']),           // V
    Key(0x1A, ['z', 'Z', 'Â', 'Å']),           // W
    Key(0x1B, ['x', 'X', '≈', '⁄']),           // X
    Key(0x1C, ['y', 'Y', 'Ú', 'Ÿ']),           // Y
    Key(0x1D, ['w', 'W', '‹', '›']),           // Z
    Key(0x1E, ['&', '1', '\0', '\0']),         // 1
    Key(0x1F, ['é', '2', 'ë', '„']),           // 2
    Key(0x20, ['"', '3', '“', '”']),           // 3
    Key(0x21, ['\'', '4', '‘', '’']),          // 4
    Key(0x22, ['(', '5', '{', '[']),           // 5
    Key(0x23, ['§', '6', '¶', 'å']),           // 6
    Key(0x24, ['è', '7', '«', '»']),           // 7
    Key(0x25, ['!', '8', '¡', 'Û']),           // 8
    Key(0x26, ['ç', '9', 'Ç', 'Á']),           // 9
    Key(0x27, ['à', '0', 'ø', 'Ø']),           // 0
    Key(0x2C, [' ', ' ', '\u{a0}', '\u{a0}']), // Space
    Key(0x2D, [')', '°', '}', ']']),           // -
    Key(0x2E, ['-', '_', '—', '–']),           // =
    Key(0x2F, ['\0', '\0', 'ô', 'Ô']),         // [
    Key(0x30, ['$', '*', '€', '¥']),           // ]
    Key(0x31, ['\0', '£', '@', '#']),          // \ (left of Return)
    Key(0x33, ['m', 'M', 'µ', 'Ó']),           // ;
    Key(0x34, ['ù', '%', 'Ù', '‰']),           // '
    Key(0x36, [';', '.', '…', '•']),           // ,
    Key(0x37, [':', '/', '÷', '\\']),          // .
    Key(0x38, ['=', '+', '≠', '±']),           // /
];

/// Accent keys: the chord, the characters it makes, and the letter typed after it for each.
pub const DEAD: &[Dead] = &[
    Dead(OPTION, 0x11, "ñÑõÕãÃ~", "nNoOaA "), // Option-N: tilde
    Dead(OPTION | SHIFT, 0x1E, "Éíóáú´", "Eioau "), // Option-Shift-1: acute
    Dead(0, 0x2F, "âû^", "au "),              // [: circumflex
    Dead(SHIFT, 0x2F, "öÖäÄüÜÿ¨", "oOaAuUy "), // Shift-[: diaeresis
    Dead(0, 0x31, "ìòÀ`", "ioA "),            // \ (left of Return): grave
];
