public import Foundation

/// The calculator row's arithmetic (plans/cmux-next/omnibar-suggestions.md,
/// "Sources"): `+ - * / % ^`, `×` and `÷`, parentheses, unary minus and
/// decimals. Pure. Input that is not a whole
/// expression with at least one operator (a plain number, a word) gives nil.
public nonisolated struct OmniboxCalculator {
    public init() {}

    /// The answer row for `text`, or nil when it is not arithmetic. Enter
    /// on it copies the answer; it never navigates or completes inline.
    public static func row(for text: String) -> BrowserSuggestion? {
        // The arithmetic and the answer text are Rust's (cmux-browser-rules `calculator.rs`, op `browser_rules_calculator_answer`).
        guard let answer = BrowserLinkRulesFFI.rules("calculator_answer", ["text": text]) as? String, let url = URL(string: "cmux-answer:" + (answer.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "0")) else {
            return nil
        }
        var row = BrowserSuggestion(kind: .answer, title: "= " + answer, detail: Strings.calculatorCopyHint, url: url, score: 999)
        row.content = answer
        row.inlineCompletable = false
        return row
    }
}
