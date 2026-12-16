use super::*;

/// Review of e840a32 (root B): read-back code never uses the lossy AX
/// readers, which take a failed read for "empty", "false" or "none".
#[test]
fn read_back_code_uses_only_strict_reads() {
    let source = include_str!("readback.rs");
    let code = &source[..source.find("#[cfg(test)]").expect("tests at the end")];
    for lossy in [
        ".elements(",
        ".element(",
        ".string(",
        ".bool(",
        ".number(",
        ".value_text()",
        ".selected_range()",
        ".frame()",
        "unwrap_or_default",
    ] {
        assert!(!code.contains(lossy), "read-back code calls the lossy {lossy}");
    }
}

/// Root B: one failed read makes the whole baseline unknown.
#[test]
fn a_failed_read_makes_the_baseline_unknown() {
    let err = super::super::sys::AX_CANNOT_COMPLETE;
    assert_eq!(all_known(vec![Ok(1), Ok(2)]), Some(vec![1, 2]));
    assert_eq!(all_known(vec![Ok(1), Err(err)]), None);
    assert_eq!(all_known(Vec::<Result<u8, AXError>>::new()), Some(vec![]));
}

/// Root A: in an Any, a sub-check whose wanted state already held
/// (states no change) never makes the whole hold, even when it holds.
#[test]
fn an_unchanged_sub_check_never_makes_any_hold() {
    let decide = |subs: &[(bool, Option<bool>)]| any_holds(subs, |s| s.0, |s| s.1);
    assert_eq!(decide(&[(false, Some(true))]), None, "already held");
    assert_eq!(decide(&[(false, Some(true)), (true, Some(true))]), Some(true));
    assert_eq!(decide(&[(true, None), (true, Some(false))]), None);
    assert_eq!(decide(&[]), None);
}

/// Already-matching alternatives cannot contribute evidence, and a later
/// alternative cannot change a positive existential verdict.
#[test]
fn compound_readback_only_probes_relevant_alternatives_until_success() {
    for (values, expected, expected_reads) in [
        (
            vec![(false, Some(true)), (true, None), (true, Some(true)), (true, Some(false))],
            Some(true),
            vec![1, 2],
        ),
        (
            vec![(true, Some(false)), (false, Some(true)), (true, None)],
            None,
            vec![0, 2],
        ),
        (vec![(false, Some(true))], None, vec![]),
        (vec![(true, Some(true)), (true, None)], Some(true), vec![0]),
    ] {
        let subs: Vec<_> = values.into_iter().enumerate().collect();
        let reads = std::cell::RefCell::new(Vec::new());
        let result = any_holds(
            &subs,
            |(_, (changed, _))| *changed,
            |(index, (_, result))| {
                reads.borrow_mut().push(*index);
                *result
            },
        );
        assert_eq!(result, expected);
        assert_eq!(reads.into_inner(), expected_reads);
    }
}

#[test]
fn typed_text_shows_only_when_more_of_it_is_there() {
    assert!(typed_shows("", "Zed", "Zed"));
    assert!(typed_shows("Zed", "ZedZed", "Zed"));
    assert!(!typed_shows("Zed", "Zed", "Zed"));
    assert!(!typed_shows("abc", "abd", "x"));
    assert!(!typed_shows("", "", ""));
}

#[test]
fn the_typed_value_inserts_at_the_caret() {
    let at = |location, length| Some(CFRange { location, length });
    assert_eq!(typed_value("ab", "Z", at(1, 0)), "aZb");
    assert_eq!(typed_value("aXXb", "Z", at(1, 2)), "aZb");
    assert_eq!(typed_value("ab", "Z", None), "abZ");
}

/// Review 9 (7): a scroll down that moved the view up, or not at all,
/// is not the scroll asked for.
#[test]
fn a_scroll_confirms_only_moving_the_way_asked() {
    assert!(moved_toward(0.2, 0.3, 1.0));
    assert!(!moved_toward(0.3, 0.2, 1.0));
    assert!(!moved_toward(0.3, 0.3, 1.0));
    assert!(moved_toward(0.3, 0.2, -1.0));
    assert!(!moved_toward(0.0, 0.0, -1.0));
}

#[test]
fn planned_scroll_requires_every_destination() {
    let dest = |value| ScrollDestination { value, tolerance: 0.001 };
    let vertical = (0.2, dest(0.6), Some(0.6));
    let horizontal = (0.4, dest(0.8), Some(0.8));
    assert_eq!(planned_scroll_holds([vertical, horizontal]), Some(true));
    assert_eq!(planned_scroll_holds([vertical, (0.4, dest(0.8), Some(0.5))]), Some(false));
    assert_eq!(planned_scroll_holds([vertical, (0.4, dest(0.8), Some(0.2))]), Some(false));
    assert_eq!(planned_scroll_holds([vertical, (0.4, dest(0.8), None)]), None);
    assert_eq!(planned_scroll_holds([(1.0, dest(1.0), Some(1.0)), horizontal]), Some(true));
    assert_eq!(planned_scroll_holds([(0.2, dest(0.6), Some(0.6005))]), Some(true));
    assert_eq!(planned_scroll_holds([(0.2, dest(0.6), Some(0.602))]), Some(false));
    assert_eq!(planned_scroll_holds([(0.4, dest(0.4005), Some(0.4))]), Some(false));
    assert_eq!(planned_scroll_holds([(0.2, dest(0.6), Some(f64::NAN))]), None);
    assert_eq!(planned_scroll_holds([]), None);
}

/// Review of e75f474 (8): typing shows at the caret, with the value
/// grown by the text; the same text elsewhere does not count.
#[test]
fn typed_text_shows_at_the_caret() {
    let at = |location, length| CFRange { location, length };
    assert!(typed_at("ab", "aZedb", "Zed", at(1, 0)));
    assert!(typed_at("aXXb", "aZb", "Z", at(1, 2)), "replacing a selection");
    assert!(typed_at("Zed", "ZedZed", "Zed", at(3, 0)), "typed at the end");
    assert!(!typed_at("ab!", "ab!Zed", "Zed", at(0, 0)), "landed elsewhere");
    assert!(!typed_at("ab", "ab", "Z", at(1, 0)), "nothing typed");
    assert!(!typed_at("ab", "aZZb", "Z", at(1, 0)), "typed twice");
    assert!(typed_at("é", "éZ", "Z", at(1, 0)), "UTF-16 offsets");
}

/// Live, Safari and Chrome: an empty ProseMirror or Lexical editor reads
/// "\n" (its empty paragraph) before typing and "Zq9 x" (or "Zq9 x\n\n")
/// after: the text landed; the break was the placeholder's.
#[test]
fn typed_text_shows_in_a_rich_editor_whose_empty_paragraph_was_a_break() {
    let at = |location, length| CFRange { location, length };
    assert!(typed_at("\n", "Zq9 x", "Zq9 x", at(0, 0)), "ProseMirror");
    assert!(typed_at("\n", "Zq9 x", "Zq9 x", at(1, 0)), "caret after the break");
    assert!(typed_at("\n", "Zq9 x\n\n", "Zq9 x", at(0, 0)), "Lexical");
    assert!(typed_at("ab\n", "abZ\n", "Z", at(2, 0)));
    assert!(!typed_at("\n", "Zq9 xZq9 x", "Zq9 x", at(0, 0)), "typed twice");
    assert!(!typed_at("\n", "\n", "Zq9 x", at(0, 0)), "nothing typed");
    assert!(!typed_at("ab\n", "Zab\n", "Z", at(2, 0)), "landed elsewhere");
    assert!(!typed_at("\n", "a\nb", "a\nb\n", at(0, 0)), "text with its own breaks stays exact");
}

/// A calculator digit: exactly one text changed, a display that took
/// the digit; two changed texts, none, or another digit say nothing.
#[test]
fn one_text_changed_ending_with_the_digit() {
    let p = |b: &str, a: &str| (Some(b.to_string()), Some(a.to_string()));
    assert!(one_changed_ending(&[p("0", "8"), p("C", "C")], '8'));
    assert!(one_changed_ending(&[p("1,23", "1,238")], '8'));
    assert!(!one_changed_ending(&[p("0", "8"), p("a", "b")], '8'), "two changed");
    assert!(!one_changed_ending(&[p("8", "8")], '8'), "none changed");
    assert!(!one_changed_ending(&[p("0", "9")], '8'), "another digit");
}

/// Review of 13dca61 (8), e840a32: a display, the old value a strict
/// prefix or cleared; not a lone label that ends with the digit.
#[test]
fn the_digit_check_reads_a_display() {
    let p = |b: &str, a: &str| (Some(b.to_string()), Some(a.to_string()));
    assert!(one_changed_ending(&[p("12", "128")], '8'));
    assert!(one_changed_ending(&[p("0", "8")], '8'));
    assert!(one_changed_ending(&[p("", "8")], '8'), "a blank display");
    assert!(!one_changed_ending(&[p("Items: 3", "Items: 8")], '8'), "a label");
    assert!(!one_changed_ending(&[p("5", "8")], '8'), "not appended");
    assert!(!one_changed_ending(&[p("12", "8")], '8'), "replaced, not appended");
}

/// Batch 2: ⌘S confirms when the document file was written after the
/// press; an unchanged or unreadable time says nothing.
#[test]
fn a_save_shows_as_a_newer_file() {
    assert!(saved(Some(100.0), Some(101.5)));
    assert!(!saved(Some(100.0), Some(100.0)));
    assert!(!saved(None, Some(100.0)), "no file before");
    assert!(!saved(Some(100.0), None));
}

#[test]
fn save_readback_requires_the_same_document_and_preserved_edit_evidence() {
    let path = "/tmp/document.txt";
    let later = Some(101.5);
    assert!(saved_document(path, Some(path), 100.0, later, Some(true), Some(false)));
    assert!(saved_document(path, Some(path), 100.0, later, None, None));
    assert!(!saved_document(path, Some("/tmp/other.txt"), 100.0, later, Some(true), Some(false)));
    assert!(!saved_document(path, None, 100.0, later, Some(true), Some(false)));
    assert!(!saved_document(path, Some(path), 100.0, later, Some(true), None));
    assert!(!saved_document(path, Some(path), 100.0, later, Some(false), None));
    assert!(!saved_document(path, Some(path), 100.0, later, None, Some(true)));
    assert!(!saved_document(path, Some(path), 100.0, later, Some(true), Some(true)));
    assert!(!saved_document(path, Some(path), 100.0, Some(100.0), Some(true), Some(false)));
    assert!(!saved_document(path, Some(path), 100.0, None, Some(true), Some(false)));
}

/// Batch 2: Finder ⌘⇧N and Notes New Note: one new row selected, by
/// name (review of e840a32: not by element identity).
#[test]
fn a_new_row_is_one_selected_row_not_seen_before() {
    let names = |v: &[&str]| v.iter().map(|s| s.to_string()).collect::<Vec<_>>();
    assert!(new_row_selected(&names(&["a", "b"]), &names(&["untitled folder"])));
    assert!(!new_row_selected(&names(&["a", "b"]), &names(&["a"])), "an old row");
    assert!(!new_row_selected(&names(&["a"]), &names(&["x", "y"])), "two selected");
    assert!(!new_row_selected(&names(&["a"]), &[]), "none selected");
}

/// Batch 2: type-to-select picked the row whose name starts with the
/// typed text; a row that does not is a wrong pick, said as such.
#[test]
fn type_select_reads_the_picked_row() {
    let one = |s: &str| vec![s.to_string()];
    assert_eq!(type_selected(&one("file-07.txt"), "file-07"), Some(true));
    assert_eq!(type_selected(&one("File-07.txt"), "file-07"), Some(true), "any case");
    assert_eq!(type_selected(&one("file-08.txt"), "file-07"), Some(false));
    assert_eq!(type_selected(&[], "file"), None);
    assert_eq!(type_selected(&[one("a"), one("b")].concat(), "a"), None, "two selected");
}

#[test]
fn rows_grew_when_any_list_has_more_rows() {
    assert!(rows_grew(&[(3, 3), (5, 6)]));
    assert!(!rows_grew(&[(3, 3), (6, 5)]));
    assert!(!rows_grew(&[]));
}

/// Review of 13dca61 (1): a failed read after the press is not a change.
#[test]
fn a_failed_menu_item_read_is_never_a_change() {
    let ok = |v: Option<&str>| -> Read { Ok(v.map(String::from)) };
    let err: Read = Err(super::super::sys::AX_CANNOT_COMPLETE);
    assert!(item_changed(&ok(Some("Hide Ruler")), &ok(Some("Show Ruler"))));
    assert!(item_changed(&ok(None), &ok(Some("\u{2713}"))), "a check mark appeared");
    assert!(!item_changed(&ok(Some("Hide Ruler")), &ok(Some("Hide Ruler"))));
    assert!(!item_changed(&ok(Some("Hide Ruler")), &err), "after-read failed");
    assert!(!item_changed(&err, &ok(Some("Show Ruler"))), "before-read failed");
}

/// Review of 13dca61 (2): a sheet is gone only when its element is
/// invalid or it left its window; a timeout says nothing.
#[test]
fn a_sheet_is_gone_only_when_invalid_or_detached() {
    let invalid: Read = Err(super::super::sys::AX_INVALID_ELEMENT);
    let timeout: Read = Err(super::super::sys::AX_CANNOT_COMPLETE);
    let alive: Read = Ok(Some("AXSheet".into()));
    assert_eq!(sheet_gone(&invalid, None), Some(true));
    assert_eq!(sheet_gone(&timeout, None), None, "a timeout is not gone");
    assert_eq!(sheet_gone(&timeout, Some(true)), None);
    assert_eq!(sheet_gone(&alive, Some(true)), None, "still a child of its window");
    assert_eq!(sheet_gone(&alive, Some(false)), Some(true), "left its window");
    assert_eq!(sheet_gone(&alive, None), None, "its window unreadable");
}

#[test]
fn checks_are_taken_once_and_bounded() {
    let mut checks = Checks::default();
    let scroll = || Check::Scroll { bars: vec![], wanted: None };
    let first = checks.add(scroll());
    assert_eq!(first.what, "scroll");
    for _ in 0..KEPT {
        checks.add(scroll());
    }
    assert!(checks.take(first.token).is_none(), "the oldest is dropped");
    let last = checks.add(scroll());
    assert!(checks.take(last.token).is_some());
    assert!(checks.take(last.token).is_none());
}

/// A slow probe must leave the pending-check registry free for another
/// action. Exercise the actual peek path with a reentrant registry operation
/// instead of depending on a slow app or a wall-clock threshold.
#[test]
fn peek_readback_does_not_hold_the_registry_lock() {
    let checks = Mutex::new(Checks::default());
    let scroll = || Check::Scroll { bars: vec![], wanted: None };
    let first = checks.lock().unwrap().add(scroll());
    let result = Checks::peek_with(&checks, first.token, |check| {
        let mut guard = checks.try_lock().expect("the probe must run outside the registry lock");
        let other = guard.add(scroll());
        assert!(guard.take(other.token).is_some());
        assert_eq!(check.what(), "scroll");
        Some(true)
    });
    assert_eq!(result, Some(true));
    let mut guard = checks.lock().unwrap();
    assert!(guard.take(first.token).is_some(), "peek does not consume the token");
    assert!(guard.take(first.token).is_none(), "final read still consumes it once");
}

/// An in-flight peek owns its snapshot through eviction, but eviction must
/// still make the final token unavailable. The read must never reinsert it.
#[test]
fn peek_readback_does_not_resurrect_an_evicted_token() {
    let checks = Mutex::new(Checks::default());
    let scroll = || Check::Scroll { bars: vec![], wanted: None };
    let first = checks.lock().unwrap().add(scroll());
    assert_eq!(
        Checks::peek_with(&checks, first.token, |check| {
            let mut guard = checks.try_lock().expect("the probe must run outside the registry lock");
            for _ in 0..KEPT {
                guard.add(scroll());
            }
            assert!(guard.take(first.token).is_none());
            assert_eq!(check.what(), "scroll");
            Some(true)
        }),
        Some(true)
    );
    assert_eq!(
        Checks::peek_with(&checks, first.token, |_| panic!("evicted check must not be read")),
        None
    );
    assert!(checks.lock().unwrap().take(first.token).is_none());
}

/// Review of 02ca109 (1): a stepper asked for 10 that stopped at 7 has
/// not reached what was wanted (one step of tolerance); a direction is
/// reached only by moving that way; a toggle only by a different value.
#[test]
fn the_wanted_value_comes_from_the_request() {
    let to = |v: &str| Wanted::from_request(v);
    assert!(!wanted_reached("5", "7", &to("10"), Some(1.0)), "stopped short");
    assert!(wanted_reached("5", "9.5", &to("10"), Some(1.0)), "within one step");
    assert!(wanted_reached("5", "6", &Wanted::Direction(1.0), None));
    assert!(!wanted_reached("5", "4", &Wanted::Direction(1.0), None), "the other way");
    assert!(!wanted_reached("5", "5", &Wanted::Direction(-1.0), None));
    assert!(wanted_reached("0", "1", &Wanted::Other, None));
    assert!(!wanted_reached("1", "1", &Wanted::Other, None));
}

/// Notes on macOS 27.0.1: its window walk ran past its bound (708
/// elements, 83 rows in its notes list), so no "New Note" read-back
/// was attached. A list search finds lists by their containers and does
/// not walk into their rows; everything else is walked as before.
#[test]
fn a_list_search_does_not_walk_into_rows() {
    for role in ["AXTable", "AXOutline", "AXList"] {
        assert!(!list_search_enters(Some(role)), "{role}");
    }
    for role in ["AXWindow", "AXSplitGroup", "AXScrollArea", "AXGroup", "AXToolbar"] {
        assert!(list_search_enters(Some(role)), "{role}");
    }
    assert!(list_search_enters(None));
}

#[test]
fn values_match_as_text_or_within_the_tolerance() {
    assert!(value_matches("abc", "abc", Some(0.0)));
    assert!(!value_matches("abc", "abd", Some(1.0)));
    assert!(value_matches("60.4", "60", Some(1.0)));
    assert!(!value_matches("62", "60", Some(1.0)));
    assert!(value_matches("1", "1.0", Some(0.0)));
}

/// Review of e28e981 (2): numbers only when the value is a number; a
/// text value compares exactly (a ZIP code "00501" is not 501).
#[test]
fn a_text_value_compares_exactly() {
    assert!(!value_matches("501", "00501", None), "text: exact");
    assert!(value_matches("00501", "00501", None));
    assert!(value_matches("501", "00501", Some(0.0)), "a number value: 501");
}

/// Exclusive selection requires agreement between the row's own flag and
/// the complete selected-row list. Missing or contradictory reads are unknown.
#[test]
fn exclusive_selection_requires_agreeing_evidence() {
    let state = |flag, rows: Option<&[u32]>| exclusive_selection(flag, rows, |row| *row == 7);
    assert_eq!(state(Some(true), Some(&[7])), Some(true));
    assert_eq!(state(Some(true), Some(&[7, 8])), Some(false));
    assert_eq!(state(Some(false), Some(&[8])), Some(false));
    assert_eq!(state(Some(false), Some(&[])), Some(false));
    assert_eq!(state(None, Some(&[7])), None);
    assert_eq!(state(Some(false), None), None);
    assert_eq!(state(Some(true), None), None);
    assert_eq!(state(Some(true), Some(&[])), None);
    assert_eq!(state(Some(true), Some(&[8])), None);
    assert_eq!(state(Some(false), Some(&[7])), None);
}

/// An empty native array is a known empty selection. An unrelated value or
/// array containing non-AX elements cannot establish a selection.
#[test]
fn selection_rows_distinguish_empty_from_malformed_native_arrays() {
    use super::super::sys::Cf;

    let empty = Cf::array(&[]).expect("empty CFArray");
    assert!(selection_rows(&empty).is_some_and(|rows| rows.is_empty()));
    let text = Cf::string("not an element").expect("CFString");
    assert!(selection_rows(&text).is_none());
    let malformed = Cf::array(&[text.ptr()]).expect("CFArray");
    assert!(selection_rows(&malformed).is_none());
}
