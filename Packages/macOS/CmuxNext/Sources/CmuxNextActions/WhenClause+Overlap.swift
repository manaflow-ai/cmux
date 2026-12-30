/// Whether two `when` clauses can hold at the same time (the editor's
/// conflicts: other entries on the same keys that may compete). The answer
/// is conservative: false only when the clauses provably exclude each other
/// (`x` and `!x`, `k == a` and `k == b`, `k == a` and `k != a`, two focus keys
/// that one focused surface never sets together, a clause that is always
/// false); anything it cannot prove, such as an `||`, may overlap.
extension WhenClause {
    public static func canOverlap(_ lhs: WhenClause?, _ rhs: WhenClause?) -> Bool {
        guard let lhs else { return rhs?.allConjuncts { $0 != .constant(false) } ?? true }
        guard let rhs else { return lhs.allConjuncts { $0 != .constant(false) } }
        if case .and = lhs {} else if case .and = rhs {} else {
            if lhs == .constant(false) || rhs == .constant(false) { return false }
            return !(lhs.excludes(rhs) || rhs.excludes(lhs))
        }
        var left: [WhenClause] = []
        guard lhs.appendConjunctsCheckingFalse(into: &left) else { return false }
        var right: [WhenClause] = []
        guard rhs.appendConjunctsCheckingFalse(into: &right) else { return false }
        for a in left {
            for b in right where a.excludes(b) || b.excludes(a) { return false }
        }
        return true
    }

    /// Whether `lhs` holding means `rhs` holds: no `rhs`, or every `&&` term of `rhs` is one of
    /// `lhs`'s. Conservative: false when it cannot prove it. New keys on `rhs` take another
    /// binding's keys on `lhs` everywhere it runs only when this holds; else only where `rhs` does.
    public static func implies(_ lhs: WhenClause?, _ rhs: WhenClause?) -> Bool {
        guard let rhs else { return true }
        guard let lhs else { return rhs.allConjuncts { $0 == .constant(true) } }
        if case .and = lhs {} else {
            return rhs.allConjuncts { $0 == .constant(true) || $0 == lhs }
        }
        var terms: [WhenClause] = []
        lhs.appendConjuncts(into: &terms)
        return rhs.allConjuncts { $0 == .constant(true) || terms.contains($0) }
    }

    /// The `&&` terms of this clause (itself when it is not an `&&`).
    nonisolated var conjuncts: [WhenClause] {
        var result: [WhenClause] = []
        appendConjuncts(into: &result)
        return result
    }

    nonisolated func allConjuncts(_ body: (WhenClause) -> Bool) -> Bool {
        if case .and(let clauses) = self {
            for clause in clauses {
                if !clause.allConjuncts(body) { return false }
            }
            return true
        }
        return body(self)
    }

    private nonisolated func appendConjuncts(into result: inout [WhenClause]) {
        if case .and(let clauses) = self {
            for clause in clauses { clause.appendConjuncts(into: &result) }
        } else {
            result.append(self)
        }
    }

    private nonisolated func appendConjunctsCheckingFalse(into result: inout [WhenClause]) -> Bool {
        if case .and(let clauses) = self {
            for clause in clauses {
                if !clause.appendConjunctsCheckingFalse(into: &result) { return false }
            }
            return true
        }
        if self == .constant(false) { return false }
        result.append(self)
        return true
    }

    /// Whether this term and `other` cannot both hold.
    private func excludes(_ other: WhenClause) -> Bool {
        switch (self, other) {
        case (.has(let key), .not(.has(let negated))):
            return key == negated
        case (.has(let key), .has(let other)):
            return ActionContext.focusKeysExclude(key, other)
        case (.equals(let key, let value), .equals(let otherKey, let otherValue)):
            return key == otherKey && value.text != otherValue.text
        case (.equals(let key, let value), .notEquals(let otherKey, let otherValue)):
            return key == otherKey && value.text == otherValue.text
        default:
            return false
        }
    }
}
