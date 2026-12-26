//! Character classes and the string comparisons the Swift parser made through Foundation and
//! `Character`: Unicode scalars are `char`s, a Swift `Character` is a grapheme cluster, and
//! Swift `String` equality is canonical equivalence.

use unicode_general_category::{GeneralCategory as G, get_general_category};
use unicode_normalization::UnicodeNormalization;
use unicode_segmentation::UnicodeSegmentation;

/// Build a 256-entry `const` lookup table from a `const fn(u8) -> T` without array indexing.
macro_rules! lut256 {
    ($f:path) => {
        [
            $f(0),
            $f(1),
            $f(2),
            $f(3),
            $f(4),
            $f(5),
            $f(6),
            $f(7),
            $f(8),
            $f(9),
            $f(10),
            $f(11),
            $f(12),
            $f(13),
            $f(14),
            $f(15),
            $f(16),
            $f(17),
            $f(18),
            $f(19),
            $f(20),
            $f(21),
            $f(22),
            $f(23),
            $f(24),
            $f(25),
            $f(26),
            $f(27),
            $f(28),
            $f(29),
            $f(30),
            $f(31),
            $f(32),
            $f(33),
            $f(34),
            $f(35),
            $f(36),
            $f(37),
            $f(38),
            $f(39),
            $f(40),
            $f(41),
            $f(42),
            $f(43),
            $f(44),
            $f(45),
            $f(46),
            $f(47),
            $f(48),
            $f(49),
            $f(50),
            $f(51),
            $f(52),
            $f(53),
            $f(54),
            $f(55),
            $f(56),
            $f(57),
            $f(58),
            $f(59),
            $f(60),
            $f(61),
            $f(62),
            $f(63),
            $f(64),
            $f(65),
            $f(66),
            $f(67),
            $f(68),
            $f(69),
            $f(70),
            $f(71),
            $f(72),
            $f(73),
            $f(74),
            $f(75),
            $f(76),
            $f(77),
            $f(78),
            $f(79),
            $f(80),
            $f(81),
            $f(82),
            $f(83),
            $f(84),
            $f(85),
            $f(86),
            $f(87),
            $f(88),
            $f(89),
            $f(90),
            $f(91),
            $f(92),
            $f(93),
            $f(94),
            $f(95),
            $f(96),
            $f(97),
            $f(98),
            $f(99),
            $f(100),
            $f(101),
            $f(102),
            $f(103),
            $f(104),
            $f(105),
            $f(106),
            $f(107),
            $f(108),
            $f(109),
            $f(110),
            $f(111),
            $f(112),
            $f(113),
            $f(114),
            $f(115),
            $f(116),
            $f(117),
            $f(118),
            $f(119),
            $f(120),
            $f(121),
            $f(122),
            $f(123),
            $f(124),
            $f(125),
            $f(126),
            $f(127),
            $f(128),
            $f(129),
            $f(130),
            $f(131),
            $f(132),
            $f(133),
            $f(134),
            $f(135),
            $f(136),
            $f(137),
            $f(138),
            $f(139),
            $f(140),
            $f(141),
            $f(142),
            $f(143),
            $f(144),
            $f(145),
            $f(146),
            $f(147),
            $f(148),
            $f(149),
            $f(150),
            $f(151),
            $f(152),
            $f(153),
            $f(154),
            $f(155),
            $f(156),
            $f(157),
            $f(158),
            $f(159),
            $f(160),
            $f(161),
            $f(162),
            $f(163),
            $f(164),
            $f(165),
            $f(166),
            $f(167),
            $f(168),
            $f(169),
            $f(170),
            $f(171),
            $f(172),
            $f(173),
            $f(174),
            $f(175),
            $f(176),
            $f(177),
            $f(178),
            $f(179),
            $f(180),
            $f(181),
            $f(182),
            $f(183),
            $f(184),
            $f(185),
            $f(186),
            $f(187),
            $f(188),
            $f(189),
            $f(190),
            $f(191),
            $f(192),
            $f(193),
            $f(194),
            $f(195),
            $f(196),
            $f(197),
            $f(198),
            $f(199),
            $f(200),
            $f(201),
            $f(202),
            $f(203),
            $f(204),
            $f(205),
            $f(206),
            $f(207),
            $f(208),
            $f(209),
            $f(210),
            $f(211),
            $f(212),
            $f(213),
            $f(214),
            $f(215),
            $f(216),
            $f(217),
            $f(218),
            $f(219),
            $f(220),
            $f(221),
            $f(222),
            $f(223),
            $f(224),
            $f(225),
            $f(226),
            $f(227),
            $f(228),
            $f(229),
            $f(230),
            $f(231),
            $f(232),
            $f(233),
            $f(234),
            $f(235),
            $f(236),
            $f(237),
            $f(238),
            $f(239),
            $f(240),
            $f(241),
            $f(242),
            $f(243),
            $f(244),
            $f(245),
            $f(246),
            $f(247),
            $f(248),
            $f(249),
            $f(250),
            $f(251),
            $f(252),
            $f(253),
            $f(254),
            $f(255),
        ]
    };
}
pub(crate) use lut256;

const fn ascii_punct_entry(b: u8) -> bool {
    matches!(b, 33..=47 | 58..=64 | 91..=96 | 123..=126)
}

/// 256-byte lookup table for ASCII punctuation (`33..=47 | 58..=64 | 91..=96 | 123..=126`).
const ASCII_PUNCT_LUT: [bool; 256] = lut256!(ascii_punct_entry);

/// Fast ASCII punctuation test for a single byte.
#[inline]
pub(crate) fn is_ascii_punct_byte(b: u8) -> bool {
    ASCII_PUNCT_LUT.get(usize::from(b)).copied().unwrap_or(false)
}

/// Fast ASCII whitespace test matching `char::is_whitespace` for bytes `< 0x80`.
#[inline]
pub(crate) fn is_ascii_ws_byte(b: u8) -> bool {
    matches!(b, b' ' | b'\t'..=b'\r')
}

/// Fast ASCII edge-character test (ASCII control or ASCII whitespace) for bytes `< 0x80`.
#[inline]
pub(crate) fn is_ascii_edge_byte(b: u8) -> bool {
    b <= 0x20 || b == 0x7F
}

/// A link destination's edge (removed) or embedded (refused) character: control, format,
/// separator or whitespace.
#[inline]
pub(crate) fn is_edge(c: char) -> bool {
    if c.is_ascii() {
        return is_ascii_edge_byte(c as u8);
    }
    matches!(
        get_general_category(c),
        G::Control | G::Format | G::SpaceSeparator | G::LineSeparator | G::ParagraphSeparator
    ) || c.is_whitespace()
}

/// Trim leading and trailing edge characters with an ASCII byte fast path.
#[inline]
pub(crate) fn trim_edges(s: &str) -> &str {
    let bytes = s.as_bytes();
    let mut start = 0usize;
    while let Some(&b) = bytes.get(start) {
        if b < 0x80 && is_ascii_edge_byte(b) {
            start = start.saturating_add(1);
        } else {
            break;
        }
    }
    let mut end = bytes.len();
    while end > start {
        let Some(&b) = bytes.get(end.saturating_sub(1)) else { break };
        if b < 0x80 && is_ascii_edge_byte(b) {
            end = end.saturating_sub(1);
        } else {
            break;
        }
    }
    let trimmed = s.get(start..end).unwrap_or_default();
    let tb = trimmed.as_bytes();
    let edge_non_ascii =
        tb.first().is_some_and(|&b| b >= 0x80) || tb.last().is_some_and(|&b| b >= 0x80);
    if edge_non_ascii { trimmed.trim_matches(is_edge) } else { trimmed }
}

/// An RFC 3986 scheme before the first ":": an ASCII letter, then letters, digits, "+", "-", ".".
#[inline]
pub(crate) fn has_scheme(s: &str) -> bool {
    let Some((head, _)) = s.split_once(':') else { return false };
    let bytes = head.as_bytes();
    let Some((&first, rest)) = bytes.split_first() else { return false };
    first.is_ascii_alphabetic()
        && rest.iter().all(|&b| b.is_ascii_alphanumeric() || matches!(b, b'+' | b'-' | b'.'))
}

/// Foundation's `CharacterSet.whitespaces`: space separators and tab.
#[inline]
pub(crate) fn is_space(c: char) -> bool {
    if c.is_ascii() {
        return c == ' ' || c == '\t';
    }
    get_general_category(c) == G::SpaceSeparator
}

/// Foundation's `CharacterSet.whitespacesAndNewlines`.
#[inline]
pub(crate) fn is_space_or_newline(c: char) -> bool {
    if c.is_ascii() {
        return matches!(c, '\t'..='\r' | ' ');
    }
    c == '\u{85}'
        || matches!(
            get_general_category(c),
            G::SpaceSeparator | G::LineSeparator | G::ParagraphSeparator
        )
}

/// `trimmingCharacters(in: .whitespaces)` with an ASCII byte fast path.
#[inline]
pub(crate) fn trim_spaces(s: &str) -> &str {
    let bytes = s.as_bytes();
    let mut start = 0usize;
    while let Some(&b) = bytes.get(start) {
        if b == b' ' || b == b'\t' {
            start = start.saturating_add(1);
        } else {
            break;
        }
    }
    let mut end = bytes.len();
    while end > start {
        let Some(&b) = bytes.get(end.saturating_sub(1)) else { break };
        if b == b' ' || b == b'\t' {
            end = end.saturating_sub(1);
        } else {
            break;
        }
    }
    let trimmed = s.get(start..end).unwrap_or_default();
    let tb = trimmed.as_bytes();
    let edge_non_ascii =
        tb.first().is_some_and(|&b| b >= 0x80) || tb.last().is_some_and(|&b| b >= 0x80);
    if edge_non_ascii { trimmed.trim_matches(is_space) } else { trimmed }
}

#[inline]
pub(crate) fn is_ws(c: char) -> bool {
    if c.is_ascii() { is_ascii_ws_byte(c as u8) } else { c.is_whitespace() }
}

/// A letter or an ASCII digit; None (outside the text) is neither.
#[inline]
pub(crate) fn is_alnum(c: Option<char>) -> bool {
    c.is_some_and(|c| if c.is_ascii() { c.is_ascii_alphanumeric() } else { c.is_alphabetic() })
}

#[inline]
pub(crate) fn is_punct(c: char) -> bool {
    if c.is_ascii() {
        return is_ascii_punct_byte(c as u8);
    }
    matches!(
        get_general_category(c),
        G::ConnectorPunctuation
            | G::DashPunctuation
            | G::OpenPunctuation
            | G::ClosePunctuation
            | G::InitialPunctuation
            | G::FinalPunctuation
            | G::OtherPunctuation
            | G::MathSymbol
            | G::CurrencySymbol
            | G::ModifierSymbol
            | G::OtherSymbol
    )
}

/// Swift's `Character.isLetter` (its first scalar is alphabetic).
pub(crate) fn grapheme_is_letter(g: &str) -> bool {
    g.chars().next().is_some_and(char::is_alphabetic)
}

/// Swift's `Character.isNumber` (its first scalar has a numeric type).
pub(crate) fn grapheme_is_number(g: &str) -> bool {
    g.chars().next().is_some_and(|c| {
        matches!(get_general_category(c), G::DecimalNumber | G::LetterNumber | G::OtherNumber)
    })
}

pub(crate) fn graphemes(s: &str) -> Vec<&str> {
    s.graphemes(true).collect()
}

/// `String.contains(Character)` for a one-scalar ASCII character.
#[inline]
pub(crate) fn contains_grapheme(s: &str, g: &str) -> bool {
    if !s.contains(g) {
        return false;
    }
    if s.is_ascii() {
        return true;
    }
    s.graphemes(true).any(|x| x == g)
}

/// Swift `String ==`: canonical equivalence.
#[inline]
pub(crate) fn canon_eq(a: &str, b: &str) -> bool {
    a == b || (!(a.is_ascii() && b.is_ascii()) && a.nfd().eq(b.nfd()))
}

#[inline]
pub(crate) fn canon_eq_opt(a: Option<&str>, b: Option<&str>) -> bool {
    match (a, b) {
        (None, None) => true,
        (Some(a), Some(b)) => canon_eq(a, b),
        _ => false,
    }
}

/// Characters ICU's `$` also matches before when they end the input.
#[inline]
pub(crate) fn is_line_terminator(c: char) -> bool {
    matches!(c, '\n' | '\u{0B}' | '\u{0C}' | '\r' | '\u{85}' | '\u{2028}' | '\u{2029}')
}

#[inline]
pub(crate) fn utf16_len(s: &str) -> usize {
    if s.is_ascii() { s.len() } else { s.chars().map(char::len_utf16).sum() }
}
