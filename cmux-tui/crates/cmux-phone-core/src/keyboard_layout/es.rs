//! Spanish: Apple's "Spanish" layout (`com.apple.keylayout.Spanish-ISO`, ISO; not "Spanish –
//! Legacy"): ñ right of L, the accent keys right of P and right of ñ, @ is Option-2. Read from
//! macOS with UCKeyTranslate (2026-12-18); iOS uses the same layout for a hardware keyboard. Each
//! row is a key by HID usage, its comment the key's U.S. label (where it sits), then what it types
//! plain, with Shift, with Option, with Option-Shift. Without the two unmeasured ISO keys, < >, \
//! and º ª are left out.

use super::{Dead, Key, OPTION, SHIFT};

/// What each key types plain, with Shift, with Option, with Option-Shift.
pub const KEYS: &[Key] = &[
    Key(0x04, ['a', 'A', 'å', 'Å']),           // A
    Key(0x05, ['b', 'B', 'ß', '\0']),          // B
    Key(0x06, ['c', 'C', '©', '\0']),          // C
    Key(0x07, ['d', 'D', '∂', '∆']),           // D
    Key(0x08, ['e', 'E', '€', '€']),           // E
    Key(0x09, ['f', 'F', 'ƒ', 'ﬁ']),           // F
    Key(0x0A, ['g', 'G', '\0', 'ﬂ']),          // G
    Key(0x0B, ['h', 'H', '™', '\0']),          // H
    Key(0x0C, ['i', 'I', '\0', '\0']),         // I
    Key(0x0D, ['j', 'J', '¶', '¯']),           // J
    Key(0x0E, ['k', 'K', '§', 'ˇ']),           // K
    Key(0x0F, ['l', 'L', '\0', '˘']),          // L
    Key(0x10, ['m', 'M', 'µ', '˚']),           // M
    Key(0x11, ['n', 'N', '\0', '˙']),          // N
    Key(0x12, ['o', 'O', 'ø', 'Ø']),           // O
    Key(0x13, ['p', 'P', 'π', '∏']),           // P
    Key(0x14, ['q', 'Q', 'œ', 'Œ']),           // Q
    Key(0x15, ['r', 'R', '®', '\0']),          // R
    Key(0x16, ['s', 'S', '∫', '\0']),          // S
    Key(0x17, ['t', 'T', '†', '‡']),           // T
    Key(0x18, ['u', 'U', '\0', '\0']),         // U
    Key(0x19, ['v', 'V', '√', '◊']),           // V
    Key(0x1A, ['w', 'W', 'æ', 'Æ']),           // W
    Key(0x1B, ['x', 'X', '∑', '›']),           // X
    Key(0x1C, ['y', 'Y', '¥', '\0']),          // Y
    Key(0x1D, ['z', 'Z', 'Ω', '‹']),           // Z
    Key(0x1E, ['1', '!', '|', 'ı']),           // 1
    Key(0x1F, ['2', '"', '@', '˝']),           // 2
    Key(0x20, ['3', '·', '#', '•']),           // 3
    Key(0x21, ['4', '$', '¢', '£']),           // 4
    Key(0x22, ['5', '%', '∞', '‰']),           // 5
    Key(0x23, ['6', '&', '¬', '\0']),          // 6
    Key(0x24, ['7', '/', '÷', '⁄']),           // 7
    Key(0x25, ['8', '(', '“', '‘']),           // 8
    Key(0x26, ['9', ')', '”', '’']),           // 9
    Key(0x27, ['0', '=', '≠', '≈']),           // 0
    Key(0x2C, [' ', ' ', '\u{a0}', '\u{a0}']), // Space
    Key(0x2D, ['\'', '?', '´', '¸']),          // -
    Key(0x2E, ['¡', '¿', '‚', '˛']),           // =
    Key(0x2F, ['\0', '\0', '[', 'ˆ']),         // [
    Key(0x30, ['+', '*', ']', '±']),           // ]
    Key(0x31, ['ç', 'Ç', '}', '»']),           // \ (left of Return)
    Key(0x33, ['ñ', 'Ñ', '\0', '˜']),          // ;
    Key(0x34, ['\0', '\0', '{', '«']),         // '
    Key(0x36, [',', ';', '„', '\0']),          // ,
    Key(0x37, ['.', ':', '…', '…']),           // .
    Key(0x38, ['-', '_', '–', '—']),           // /
];

/// Accent keys: the chord, the characters it makes, and the letter typed after it for each.
pub const DEAD: &[Dead] = &[
    Dead(0, 0x2F, "àÀèÈìÌòÒùÙ`", "aAeEiIoOuU "), // [: grave
    Dead(SHIFT, 0x2F, "âÂêÊîÎôÔûÛ^", "aAeEiIoOuU "), // Shift-[: circumflex
    Dead(OPTION, 0x33, "ãÃõÕ~", "aAoO "),        // Option-;: tilde
    Dead(0, 0x34, "áÁéÉíÍóÓúÚ", "aAeEiIoOuU"),   // ': acute
    Dead(SHIFT, 0x34, "äÄëËïÏöÖüÜÿŸ¨", "aAeEiIoOuUyY "), // Shift-': diaeresis
];
