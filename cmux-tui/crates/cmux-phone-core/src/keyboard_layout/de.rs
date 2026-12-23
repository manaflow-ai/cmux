//! German: Apple's "German" layout (`com.apple.keylayout.German`, ISO, QWERTZ): Y and Z swap, the
//! umlauts sit right of P and L, @ is Option-L and the brackets are Option-5 to Option-9. Read from
//! macOS with UCKeyTranslate (2026-12-18); iOS uses the same layout for a hardware keyboard. Each
//! row is a key by HID usage, its comment the key's U.S. label (where it sits), then what it types
//! plain, with Shift, with Option, with Option-Shift. Without the two unmeasured ISO keys, < > and
//! the ^ key's own place are left out: ^ is Option-Shift-6 then Space.

use super::{Dead, Key, OPTION, SHIFT};

/// What each key types plain, with Shift, with Option, with Option-Shift.
pub const KEYS: &[Key] = &[
    Key(0x04, ['a', 'A', 'å', 'Å']),           // A
    Key(0x05, ['b', 'B', '∫', '‹']),           // B
    Key(0x06, ['c', 'C', 'ç', 'Ç']),           // C
    Key(0x07, ['d', 'D', '∂', '™']),           // D
    Key(0x08, ['e', 'E', '€', '‰']),           // E
    Key(0x09, ['f', 'F', 'ƒ', 'Ï']),           // F
    Key(0x0A, ['g', 'G', '©', 'Ì']),           // G
    Key(0x0B, ['h', 'H', 'ª', 'Ó']),           // H
    Key(0x0C, ['i', 'I', '⁄', 'Û']),           // I
    Key(0x0D, ['j', 'J', 'º', 'ı']),           // J
    Key(0x0E, ['k', 'K', '∆', 'ˆ']),           // K
    Key(0x0F, ['l', 'L', '@', 'ﬂ']),           // L
    Key(0x10, ['m', 'M', 'µ', '˘']),           // M
    Key(0x11, ['n', 'N', '\0', '›']),          // N
    Key(0x12, ['o', 'O', 'ø', 'Ø']),           // O
    Key(0x13, ['p', 'P', 'π', '∏']),           // P
    Key(0x14, ['q', 'Q', '«', '»']),           // Q
    Key(0x15, ['r', 'R', '®', '¸']),           // R
    Key(0x16, ['s', 'S', '‚', 'Í']),           // S
    Key(0x17, ['t', 'T', '†', '˝']),           // T
    Key(0x18, ['u', 'U', '\0', 'Á']),          // U
    Key(0x19, ['v', 'V', '√', '◊']),           // V
    Key(0x1A, ['w', 'W', '∑', '„']),           // W
    Key(0x1B, ['x', 'X', '≈', 'Ù']),           // X
    Key(0x1C, ['z', 'Z', 'Ω', 'ˇ']),           // Y
    Key(0x1D, ['y', 'Y', '¥', '‡']),           // Z
    Key(0x1E, ['1', '!', '¡', '¬']),           // 1
    Key(0x1F, ['2', '"', '“', '”']),           // 2
    Key(0x20, ['3', '§', '¶', '#']),           // 3
    Key(0x21, ['4', '$', '¢', '£']),           // 4
    Key(0x22, ['5', '%', '[', 'ﬁ']),           // 5
    Key(0x23, ['6', '&', ']', '\0']),          // 6
    Key(0x24, ['7', '/', '|', '\\']),          // 7
    Key(0x25, ['8', '(', '{', '˜']),           // 8
    Key(0x26, ['9', ')', '}', '·']),           // 9
    Key(0x27, ['0', '=', '≠', '¯']),           // 0
    Key(0x2C, [' ', ' ', '\u{a0}', '\u{a0}']), // Space
    Key(0x2D, ['ß', '?', '¿', '˙']),           // -
    Key(0x2E, ['\0', '\0', '\'', '˚']),        // =
    Key(0x2F, ['ü', 'Ü', '•', '°']),           // [
    Key(0x30, ['+', '*', '±', '\0']),          // ]
    Key(0x31, ['#', '\'', '‘', '’']),          // \ (left of Return)
    Key(0x33, ['ö', 'Ö', 'œ', 'Œ']),           // ;
    Key(0x34, ['ä', 'Ä', 'æ', 'Æ']),           // '
    Key(0x36, [',', ';', '∞', '˛']),           // ,
    Key(0x37, ['.', ':', '…', '÷']),           // .
    Key(0x38, ['-', '_', '–', '—']),           // /
];

/// Accent keys: the chord, the characters it makes, and the letter typed after it for each.
pub const DEAD: &[Dead] = &[
    Dead(OPTION, 0x11, "ãÃñÑõÕ~", "aAnNoO "), // Option-N: tilde
    Dead(OPTION, 0x18, "ëËïÿŸ¨", "eEiyY "),   // Option-U: diaeresis
    Dead(OPTION | SHIFT, 0x23, "âÂêÊîÎôÔû^", "aAeEiIoOu "), // Option-Shift-6: circumflex
    Dead(0, 0x2E, "áéÉíóúÚ´", "aeEiouU "),    // =: acute
    Dead(SHIFT, 0x2E, "àÀèÈìòÒù`", "aAeEioOu "), // Shift-=: grave
];
