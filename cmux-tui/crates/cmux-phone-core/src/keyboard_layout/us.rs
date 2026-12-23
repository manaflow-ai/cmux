//! U.S.: Apple's "U.S." layout (`com.apple.keylayout.US`, ANSI). Read from macOS with
//! UCKeyTranslate (2026-12-18); iOS uses the same layout for a hardware keyboard. Each row is a key
//! by HID usage, its comment the key's U.S. label (where it sits), then what it types plain, with
//! Shift, with Option, with Option-Shift. The key left of 1 (0x35) is ` and ~ on this ANSI layout
//! and stays in.

use super::{Dead, Key, OPTION};

/// What each key types plain, with Shift, with Option, with Option-Shift.
pub const KEYS: &[Key] = &[
    Key(0x04, ['a', 'A', 'å', 'Å']),           // A
    Key(0x05, ['b', 'B', '∫', 'ı']),           // B
    Key(0x06, ['c', 'C', 'ç', 'Ç']),           // C
    Key(0x07, ['d', 'D', '∂', 'Î']),           // D
    Key(0x08, ['e', 'E', '\0', '´']),          // E
    Key(0x09, ['f', 'F', 'ƒ', 'Ï']),           // F
    Key(0x0A, ['g', 'G', '©', '˝']),           // G
    Key(0x0B, ['h', 'H', '˙', 'Ó']),           // H
    Key(0x0C, ['i', 'I', '\0', 'ˆ']),          // I
    Key(0x0D, ['j', 'J', '∆', 'Ô']),           // J
    Key(0x0E, ['k', 'K', '˚', '\0']),          // K
    Key(0x0F, ['l', 'L', '¬', 'Ò']),           // L
    Key(0x10, ['m', 'M', 'µ', 'Â']),           // M
    Key(0x11, ['n', 'N', '\0', '˜']),          // N
    Key(0x12, ['o', 'O', 'ø', 'Ø']),           // O
    Key(0x13, ['p', 'P', 'π', '∏']),           // P
    Key(0x14, ['q', 'Q', 'œ', 'Œ']),           // Q
    Key(0x15, ['r', 'R', '®', '‰']),           // R
    Key(0x16, ['s', 'S', 'ß', 'Í']),           // S
    Key(0x17, ['t', 'T', '†', 'ˇ']),           // T
    Key(0x18, ['u', 'U', '\0', '¨']),          // U
    Key(0x19, ['v', 'V', '√', '◊']),           // V
    Key(0x1A, ['w', 'W', '∑', '„']),           // W
    Key(0x1B, ['x', 'X', '≈', '˛']),           // X
    Key(0x1C, ['y', 'Y', '¥', 'Á']),           // Y
    Key(0x1D, ['z', 'Z', 'Ω', '¸']),           // Z
    Key(0x1E, ['1', '!', '¡', '⁄']),           // 1
    Key(0x1F, ['2', '@', '™', '€']),           // 2
    Key(0x20, ['3', '#', '£', '‹']),           // 3
    Key(0x21, ['4', '$', '¢', '›']),           // 4
    Key(0x22, ['5', '%', '∞', 'ﬁ']),           // 5
    Key(0x23, ['6', '^', '§', 'ﬂ']),           // 6
    Key(0x24, ['7', '&', '¶', '‡']),           // 7
    Key(0x25, ['8', '*', '•', '°']),           // 8
    Key(0x26, ['9', '(', 'ª', '·']),           // 9
    Key(0x27, ['0', ')', 'º', '‚']),           // 0
    Key(0x2C, [' ', ' ', '\u{a0}', '\u{a0}']), // Space
    Key(0x2D, ['-', '_', '–', '—']),           // -
    Key(0x2E, ['=', '+', '≠', '±']),           // =
    Key(0x2F, ['[', '{', '“', '”']),           // [
    Key(0x30, [']', '}', '‘', '’']),           // ]
    Key(0x31, ['\\', '|', '«', '»']),          // \ (left of Return)
    Key(0x33, [';', ':', '…', 'Ú']),           // ;
    Key(0x34, ['\'', '"', 'æ', 'Æ']),          // '
    Key(0x35, ['`', '~', '\0', '`']),          // ` (left of 1)
    Key(0x36, [',', '<', '≤', '¯']),           // ,
    Key(0x37, ['.', '>', '≥', '˘']),           // .
    Key(0x38, ['/', '?', '÷', '¿']),           // /
];

/// Accent keys: the chord, the characters it makes, and the letter typed after it for each.
pub const DEAD: &[Dead] = &[
    Dead(OPTION, 0x08, "áéÉíóú", "aeEiou"),   // Option-E: acute
    Dead(OPTION, 0x0C, "âêÊîôûÛ", "aeEiouU"), // Option-I: circumflex
    Dead(OPTION, 0x11, "ãÃñÑõÕ", "aAnNoO"),   // Option-N: tilde
    Dead(OPTION, 0x18, "äÄëËïöÖüÜÿŸ", "aAeEioOuUyY"), // Option-U: diaeresis
    Dead(OPTION, 0x35, "àÀèÈìÌòùÙ", "aAeEiIouU"), // Option-` (left of 1): grave
];
