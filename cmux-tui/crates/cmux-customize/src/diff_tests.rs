use super::unified;

#[test]
fn equal_texts_have_no_diff() {
    assert_eq!(unified("a\nb\n", "a\nb\n"), None);
}

#[test]
fn one_changed_line_shows_with_its_context() {
    let old = "1\n2\n3\n4\n5\n6\n7\n8\n9\n";
    let new = "1\n2\n3\n4\nfive\n6\n7\n8\n9\n";
    assert_eq!(unified(old, new).unwrap(), "@@ -2,7 +2,7 @@\n 2\n 3\n 4\n-5\n+five\n 6\n 7\n 8\n");
}

#[test]
fn a_new_file_is_all_additions() {
    assert_eq!(unified("", "a\nb\n").unwrap(), "@@ -0,0 +1,2 @@\n+a\n+b\n");
}

#[test]
fn a_removed_tail_keeps_its_context() {
    assert_eq!(unified("a\nb\nc\n", "a\n").unwrap(), "@@ -1,3 +1,1 @@\n a\n-b\n-c\n");
}

#[test]
fn two_far_changes_are_two_hunks() {
    let old: String = (1..=30).map(|n| format!("{n}\n")).collect();
    let new = old.replace("\n3\n", "\nthree\n").replace("\n27\n", "\ntwenty-seven\n");
    let diff = unified(&old, &new).unwrap();
    assert_eq!(diff.matches("@@ -").count(), 2, "{diff}");
    assert!(diff.contains("-27\n+twenty-seven\n"));
}

#[test]
fn myers_diff_handles_disjoint_repeats_and_scattered_hunks() {
    // Completely disjoint texts emit removals before additions.
    assert_eq!(unified("a\nb\n", "c\nd\n").unwrap(), "@@ -1,2 +1,2 @@\n-a\n-b\n+c\n+d\n");
    // Complete removal to empty file.
    assert_eq!(unified("x\ny\n", "").unwrap(), "@@ -1,2 +0,0 @@\n-x\n-y\n");
    // Repeated identical lines with an interior edit keep minimal hunks.
    let old = "dup\ndup\ndup\ndup\ndup\n";
    let new = "dup\ndup\nchanged\ndup\ndup\n";
    let d = unified(old, new).unwrap();
    assert_eq!(d.matches("-dup\n").count(), 1, "{d}");
    assert_eq!(d.matches("+changed\n").count(), 1, "{d}");
    // Scattered edits across 500 lines produce exact separate hunks.
    let old_lines: Vec<String> = (1..=500).map(|i| format!("line-{i:04}")).collect();
    let mut new_lines = old_lines.clone();
    new_lines[40] = "edited-0041".to_owned();
    new_lines[250] = "edited-0251".to_owned();
    new_lines[460] = "edited-0461".to_owned();
    let diff = unified(&old_lines.join("\n"), &new_lines.join("\n")).unwrap();
    assert_eq!(diff.matches("@@ -").count(), 3, "{diff}");
    assert!(diff.contains("-line-0041\n+edited-0041\n"), "{diff}");
    assert!(diff.contains("-line-0251\n+edited-0251\n"), "{diff}");
    assert!(diff.contains("-line-0461\n+edited-0461\n"), "{diff}");
}
