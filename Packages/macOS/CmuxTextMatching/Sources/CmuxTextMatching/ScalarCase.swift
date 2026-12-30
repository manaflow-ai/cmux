/// One scalar's simple lowercase mapping, the one Go's `unicode.ToLower` and Darwin's
/// `towlower` use, which fzf and fnmatch(3) fold case with.
enum ScalarCase {
    /// The simple lowercase mapping of `scalar`; scalars without one map to themselves.
    static func lowercased(_ scalar: UInt32) -> UInt32 {
        if scalar <= 127 {
            return (0x41...0x5A).contains(scalar) ? scalar + 32 : scalar
        }
        // U+0130's full mapping is i plus a combining dot; its simple mapping is i. It is
        // the only scalar whose full mapping has more than one scalar.
        if scalar == 0x130 { return 0x69 }
        guard let unicodeScalar = Unicode.Scalar(scalar) else { return scalar }
        let mapped = unicodeScalar.properties.lowercaseMapping.unicodeScalars
        guard mapped.count == 1, let only = mapped.first else { return scalar }
        return only.value
    }

    /// `text` with every scalar mapped by ``lowercased(_:)``, as Go's `strings.ToLower`
    /// does. Unlike `String.lowercased()`, it never turns one scalar into several.
    static func lowercased(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            scalars.append(Unicode.Scalar(lowercased(scalar.value)) ?? scalar)
        }
        return String(scalars)
    }
}
