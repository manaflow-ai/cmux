public import CmuxNextBridge
public import CmuxNextHomeModel
public import CmuxNextSidebar

extension SidebarChiefAvatar {
    /// The same face Home resolved for this Chief; the unchanged default is its CH monogram.
    public init(home: HomeChiefAvatar?) {
        switch HomeChiefAvatar.resolved(home) {
        case .picture(let url): self = .picture(url)
        case .text(let text): self = .text(text)
        }
    }
}

extension SidebarRowFeed {
    /// `laneRowSource(chiefAvatar:)` for `chiefFaces`, each listed Chief's face. The source hands them to every row's
    /// mapping by value, so it names them to the pass's face buffers (`faces`): a section that a pass kept
    /// (`SidebarFaceBatch.keeping`) is named again when they change, and takes the new faces as every row did before.
    @MainActor public func laneRowSource(chiefFaces: [String: HomeChiefAvatar], keptIn faces: SidebarFaceBatch?) -> SidebarMapping.RowSource {
        faces?.rowInputs = AnyHashable(chiefFaces)
        return laneRowSource(chiefAvatar: { SidebarChiefAvatar(home: chiefFaces[$0]) })
    }
}
