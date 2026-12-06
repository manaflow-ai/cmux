/// The localized words a ``FindPillView`` shows and speaks. Each surface's module owns its
/// strings catalog, so the caller resolves them.
public struct FindPillLabels: Sendable {
    /// The field's placeholder and accessibility label ("Find").
    public var placeholder: String
    /// The previous-match button's tooltip and accessibility label.
    public var previous: String
    /// The next-match button's tooltip and accessibility label.
    public var next: String
    /// The close button's tooltip and accessibility label.
    public var close: String
    /// The match-case toggle's tooltip, or nil where the search cannot match case (the
    /// terminal: Ghostty matches case-insensitively), which leaves the toggle out.
    public var matchCase: String?
    /// The whole-word toggle's tooltip, or nil where the search has none.
    public var wholeWord: String?
    /// The regular-expression toggle's tooltip, or nil where the search has none.
    public var regex: String?
    /// The actions the previous- and next-match buttons run where they are registry actions (`findPrevious`,
    /// `findNext`): each button's tooltip ends in that action's key as bound now. Nil: the button shows no key.
    public var previousAction: String?
    public var nextAction: String?

    /// - Parameters:
    ///   - placeholder: The field's placeholder.
    ///   - previous: The previous-match button's label.
    ///   - next: The next-match button's label.
    ///   - close: The close button's label.
    ///   - matchCase: The match-case toggle's label; nil leaves the toggle out.
    ///   - wholeWord: The whole-word toggle's label; nil leaves the toggle out.
    ///   - regex: The regular-expression toggle's label; nil leaves the toggle out.
    ///   - previousAction: The action the previous-match button runs, for its tooltip's key.
    ///   - nextAction: The action the next-match button runs, for its tooltip's key.
    public init(placeholder: String, previous: String, next: String, close: String, matchCase: String? = nil,
                wholeWord: String? = nil, regex: String? = nil, previousAction: String? = nil, nextAction: String? = nil) {
        self.placeholder = placeholder
        self.previous = previous
        self.next = next
        self.close = close
        self.matchCase = matchCase
        self.wholeWord = wholeWord
        self.regex = regex
        self.previousAction = previousAction
        self.nextAction = nextAction
    }
}
