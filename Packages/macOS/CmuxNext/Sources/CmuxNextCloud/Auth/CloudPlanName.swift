/// A plan id as the person reads it, the one mapping every plan label in the app takes (the account menu's team
/// rows, Settings > Accounts, the billing card, the welcome card). Classic cmux plans keep the ids web billing
/// sells them under (`go` is Plus) and read by their tier; cmux NEXT's own plans read "NEXT <tier>". A classic
/// subscriber's plan (`go`, `pro`, `max`, `team`, `founders`) is never read as another plan or as Free.
/// Product names: never translated.
public nonisolated struct CloudPlanName {
    public nonisolated init() {}
    /// The tier's name: `go` "Plus", `pro` "Pro", `founders` "Founders", `next_pro` "NEXT Pro"; an id this build does
    /// not know reads as its words, capitalized (`company_max` "Company Max").
    public static func tier(_ id: String) -> String {
        let id = id.trimmingCharacters(in: .whitespaces).lowercased()
        switch id {
        case "go", "plus": return "Plus"
        case "pro": return "Pro"
        case "max": return "Max"
        case "team": return "Team"
        case "founders": return "Founders"
        case "free": return "Free"
        default:
            if id.hasPrefix("next_") { return "NEXT " + words(String(id.dropFirst(5))) }
            return words(id)
        }
    }

    /// The product name: "cmux Plus", "cmux Pro", "cmux NEXT Max".
    public static func product(_ id: String) -> String { "cmux " + tier(id) }

    private static func words(_ id: String) -> String {
        id.split(whereSeparator: { $0 == "_" || $0 == "-" || $0 == " " })
            .map { $0.prefix(1).uppercased() + $0.dropFirst() }
            .joined(separator: " ")
    }
}
