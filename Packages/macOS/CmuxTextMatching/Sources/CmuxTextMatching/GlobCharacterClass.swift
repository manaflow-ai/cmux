/// A POSIX character class inside a glob bracket, as the C locale defines it.
enum GlobCharacterClass: String, Sendable, CaseIterable {
    case alnum, alpha, blank, cntrl, digit, graph, lower, print, punct, space, upper, xdigit

    /// Whether `scalar` belongs to the class. Non-ASCII scalars use their Unicode properties,
    /// which are looked up only for them and only as far as the class needs.
    func contains(_ scalar: UInt32) -> Bool {
        if scalar <= 127 { return containsASCII(scalar) }
        guard let character = Unicode.Scalar(scalar) else { return false }
        let properties = character.properties
        switch self {
        case .alnum, .alpha: return properties.isAlphabetic
        case .blank, .digit, .xdigit: return false
        case .cntrl: return properties.generalCategory == .control
        case .graph, .print: return !properties.isWhitespace && properties.generalCategory != .control
        case .lower: return properties.isLowercase
        case .punct:
            return !properties.isWhitespace && properties.generalCategory != .control && !properties.isAlphabetic
        case .space: return properties.isWhitespace
        case .upper: return properties.isUppercase
        }
    }

    private func containsASCII(_ scalar: UInt32) -> Bool {
        let isUpper = (0x41...0x5A).contains(scalar)
        let isLower = (0x61...0x7A).contains(scalar)
        let isDigit = (0x30...0x39).contains(scalar)
        let isGraph = (0x21...0x7E).contains(scalar)
        switch self {
        case .alnum: return isUpper || isLower || isDigit
        case .alpha: return isUpper || isLower
        case .blank: return scalar == 0x20 || scalar == 0x09
        case .cntrl: return scalar < 0x20 || scalar == 0x7F
        case .digit: return isDigit
        case .graph: return isGraph
        case .lower: return isLower
        case .print: return isGraph || scalar == 0x20
        case .punct: return isGraph && !isUpper && !isLower && !isDigit
        case .space: return scalar == 0x20 || (0x09...0x0D).contains(scalar)
        case .upper: return isUpper
        case .xdigit: return isDigit || (0x41...0x46).contains(scalar) || (0x61...0x66).contains(scalar)
        }
    }
}
