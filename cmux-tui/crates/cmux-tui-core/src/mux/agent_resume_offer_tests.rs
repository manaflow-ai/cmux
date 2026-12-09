use super::program_word;

#[test]
fn the_program_word_skips_assignments_and_prefixes() {
    assert_eq!(program_word("agy --model x").as_deref(), Some("agy"));
    assert_eq!(program_word("  /opt/bin/gemini").as_deref(), Some("/opt/bin/gemini"));
    assert_eq!(program_word("FOO=1 BAR_2=x agy").as_deref(), Some("agy"));
    assert_eq!(program_word("exec env DEBUG=1 nohup opencode").as_deref(), Some("opencode"));
    assert_eq!(program_word("'agy' chat").as_deref(), Some("agy"));
    // An `=` inside a path is no assignment.
    assert_eq!(program_word("./a=b/agy").as_deref(), Some("./a=b/agy"));
    // A prefix's options, and an alias-bypass backslash.
    assert_eq!(program_word("env -i agy").as_deref(), Some("agy"));
    assert_eq!(program_word("time -p agy").as_deref(), Some("agy"));
    assert_eq!(program_word("\\agy").as_deref(), Some("agy"));
    // An option before any prefix is the program's own word.
    assert_eq!(program_word("-x agy").as_deref(), Some("-x"));
    assert_eq!(program_word(""), None);
    assert_eq!(program_word("   "), None);
}
