//! Italian: Apple's "Italian" layout (`com.apple.keylayout.Italian-Pro`, ISO, QWERTY; not "Italian
//! – QZERTY"): è right of P, ò and à right of L, ù left of Return, ì left of Backspace, @ is
//! Option-ò and # Option-à. Read from macOS with UCKeyTranslate (2026-12-18); iOS uses the same
//! layout for a hardware keyboard. Each row is a key by HID usage, its comment the key's U.S. label
//! (where it sits), then what it types plain, with Shift, with Option, with Option-Shift. Without
//! the two unmeasured ISO keys, < >, \ and | are left out.

use super::{Dead, Key, OPTION};

/// What each key types plain, with Shift, with Option, with Option-Shift.
pub const KEYS: &[Key] = &[
    Key(0x04, ['a', 'A', 'å', 'Å']),           // A
    Key(0x05, ['b', 'B', '∫', 'Í']),           // B
    Key(0x06, ['c', 'C', '©', 'Á']),           // C
    Key(0x07, ['d', 'D', '∂', '˘']),           // D
    Key(0x08, ['e', 'E', '€', 'È']),           // E
    Key(0x09, ['f', 'F', 'ƒ', '˙']),           // F
    Key(0x0A, ['g', 'G', '∞', '˚']),           // G
    Key(0x0B, ['h', 'H', '∆', '¸']),           // H
    Key(0x0C, ['i', 'I', 'œ', 'Œ']),           // I
    Key(0x0D, ['j', 'J', 'ª', '˝']),           // J
    Key(0x0E, ['k', 'K', 'º', '˛']),           // K
    Key(0x0F, ['l', 'L', '¬', 'ˇ']),           // L
    Key(0x10, ['m', 'M', 'µ', 'Ú']),           // M
    Key(0x11, ['n', 'N', '\0', 'Ó']),          // N
    Key(0x12, ['o', 'O', 'ø', 'Ø']),           // O
    Key(0x13, ['p', 'P', 'π', '∏']),           // P
    Key(0x14, ['q', 'Q', '„', '‚']),           // Q
    Key(0x15, ['r', 'R', '®', 'Ì']),           // R
    Key(0x16, ['s', 'S', 'ß', '¯']),           // S
    Key(0x17, ['t', 'T', '™', 'Ò']),           // T
    Key(0x18, ['u', 'U', '\0', 'Ù']),          // U
    Key(0x19, ['v', 'V', '√', 'É']),           // V
    Key(0x1A, ['w', 'W', 'Ω', 'À']),           // W
    Key(0x1B, ['x', 'X', '†', '‡']),           // X
    Key(0x1C, ['y', 'Y', 'æ', 'Æ']),           // Y
    Key(0x1D, ['z', 'Z', '∑', '\0']),          // Z
    Key(0x1E, ['1', '!', '«', '»']),           // 1
    Key(0x1F, ['2', '"', '“', '”']),           // 2
    Key(0x20, ['3', '£', '‘', '’']),           // 3
    Key(0x21, ['4', '$', '¥', '¢']),           // 4
    Key(0x22, ['5', '%', '~', '‰']),           // 5
    Key(0x23, ['6', '&', '‹', '›']),           // 6
    Key(0x24, ['7', '/', '÷', '⁄']),           // 7
    Key(0x25, ['8', '(', '\0', '\0']),         // 8
    Key(0x26, ['9', ')', '\0', '\0']),         // 9
    Key(0x27, ['0', '=', '≠', '≈']),           // 0
    Key(0x2C, [' ', ' ', '\u{a0}', '\u{a0}']), // Space
    Key(0x2D, ['\'', '?', '¡', '¿']),          // -
    Key(0x2E, ['ì', '^', '\0', '±']),          // =
    Key(0x2F, ['è', 'é', '[', '{']),           // [
    Key(0x30, ['+', '*', ']', '}']),           // ]
    Key(0x31, ['ù', '§', '¶', '◊']),           // \ (left of Return)
    Key(0x33, ['ò', 'ç', '@', 'Ç']),           // ;
    Key(0x34, ['à', '°', '#', '∞']),           // '
    Key(0x36, [',', ';', '…', '\0']),          // ,
    Key(0x37, ['.', ':', '•', '·']),           // .
    Key(0x38, ['-', '_', '–', '—']),           // /
];

/// Accent keys: the chord, the characters it makes, and the letter typed after it for each.
pub const DEAD: &[Dead] = &[
    Dead(OPTION, 0x11, "ãÃñÑõÕ˜", "aAnNoO "), // Option-N: tilde
    Dead(OPTION, 0x18, "äÄëËïÏöÖüÜÿŸ¨", "aAeEiIoOuUyY "), // Option-U: diaeresis
    Dead(OPTION, 0x25, "áíóú´", "aiou "),     // Option-8: acute
    Dead(OPTION, 0x26, "`", " "),             // Option-9: grave
    Dead(OPTION, 0x2E, "âÂêÊîÎôÔûÛˆ", "aAeEiIoOuU "), // Option-=: circumflex
];
