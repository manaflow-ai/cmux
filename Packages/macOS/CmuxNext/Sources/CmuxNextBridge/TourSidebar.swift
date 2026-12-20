public import CmuxNextSidebar

/// The tour's jump-to-unread example must not write to the user's sidebar document.
public struct TourSidebar: Hashable {
    public let members: Set<String>
    let first: String?

    public init(members: Set<String>, first: String?) {
        self.members = members
        self.first = first
    }

    public func applying(to sections: [SidebarRowSection]) -> [SidebarRowSection] {
        var result = SidebarRowSection.filter(sections, members: members)
        guard let first else { return result }
        for index in result.indices {
            let nodes = result[index].nodes
            guard let source = nodes.firstIndex(where: { $0.id == .workspace(.init(first)) }),
                  let start = nodes.firstIndex(where: { if case .workspace = $0 { true } else { false } }),
                  source > start else { continue }
            let row = result[index].nodes.remove(at: source)
            result[index].nodes.insert(row, at: start)
            break
        }
        return result
    }
}
