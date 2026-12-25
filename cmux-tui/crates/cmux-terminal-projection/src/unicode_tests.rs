use super::*;

#[test]
fn widths_are_ghosttys() {
    assert_eq!(width('a'), 1);
    assert_eq!(width('\u{301}'), 0);
    assert_eq!(width('\u{200D}'), 0);
    assert_eq!(width('\u{FE0F}'), 0);
    assert_eq!(width('漢'), 2);
    assert_eq!(width('🇯'), 2);
    assert_eq!(width('👍'), 2);
    assert_eq!(width('🏽'), 2);
    assert_eq!(width('\u{2E3B}'), 2);
    assert_eq!(width('\u{20E3}'), 0);
    assert_eq!(width('\u{1160}'), 0);
    assert_eq!(width('\u{93F}'), 1);
}

#[test]
fn clusters_join_and_break() {
    assert!(!is_break("e", '\u{301}'));
    assert!(!is_break("👨", '\u{200D}'));
    assert!(!is_break("👨\u{200D}", '👩'));
    assert!(is_break("👨", '👩'));
    assert!(!is_break("🇯", '🇵'));
    assert!(is_break("🇯🇵", '🇺'));
    assert!(is_break("a", '漢'));
    assert!(!is_break("👍", '🏽'));
    assert!(!is_break("स\u{94D}", 'त'));
    assert_eq!(width_effect('❤', '\u{FE0F}'), WidthEffect::Wide);
    assert_eq!(width_effect('a', '\u{FE0F}'), WidthEffect::Ignore);
    assert_eq!(width_effect('☺', '\u{FE0E}'), WidthEffect::Narrow);
    assert_eq!(width_effect('e', '\u{301}'), WidthEffect::NoChange);
    assert_eq!(width_effect('क', '\u{93F}'), WidthEffect::Wide);
    assert_eq!(width_effect('a', '🏽'), WidthEffect::NoChange);
}

#[test]
fn width_fast_paths_match_full_table() {
    for cp in 0u32..=0x10_FFFF {
        let Some(ch) = char::from_u32(cp) else { continue };
        let expected = if cp <= 0xFF {
            1
        } else {
            tables::WIDTH
                .binary_search_by(|&(a, b, _)| {
                    if b < cp {
                        std::cmp::Ordering::Less
                    } else if a > cp {
                        std::cmp::Ordering::Greater
                    } else {
                        std::cmp::Ordering::Equal
                    }
                })
                .ok()
                .and_then(|i| tables::WIDTH.get(i))
                .map_or(1, |&(_, _, w)| usize::from(w))
        };
        assert_eq!(width(ch), expected, "U+{cp:04X}");
    }
}

#[test]
fn is_break_char_matches_is_break() {
    let samples = [
        'a', 'e', ' ', '\u{301}', '\u{200D}', '\u{FE0F}', '\u{FE0E}', '漢', 'あ', 'ア', '가', '🇯',
        '🇵', '👍', '🏽', '👨', '👩', 'क', '\u{93F}', '\u{94D}', '\u{600}', '\u{1100}', '\u{1161}',
        '\u{11A8}',
    ];
    for prev in samples {
        let s = prev.to_string();
        for ch in samples {
            assert_eq!(is_break_char(prev, ch), is_break(&s, ch), "prev={prev:?} ch={ch:?}");
        }
    }
}

#[test]
fn is_prepend_fast_path_matches_table() {
    for cp in 0u32..=0x10_FFFF {
        let expected =
            !(0x1F3FB..=0x1F3FF).contains(&cp) && in_ranges(cp, tables::ZERO_IN_GRAPHEME);
        assert_eq!(is_prepend(cp), expected, "U+{cp:04X}");
    }
}
