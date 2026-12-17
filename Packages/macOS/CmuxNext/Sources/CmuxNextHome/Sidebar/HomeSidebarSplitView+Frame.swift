import AppKit
import CmuxNextHomeModel

// MARK: Chief frame header (Debug Settings > Home > Chief frame)

extension HomeSidebarSplitView {
    /// The chat on screen in the column (breadth first: it sits near the column's top).
    func shownTranscript() -> HomeNativeTranscriptView? {
        var queue: [NSView] = [chatColumn.content]
        var index = 0
        while index < queue.count, index < 64 {
            let view = queue[index]
            index += 1
            if let transcript = view as? HomeNativeTranscriptView, !transcript.isHiddenOrHasHiddenAncestor { return transcript }
            queue.append(contentsOf: view.subviews)
        }
        return nil
    }

    /// The frame header's title for the chat on screen: its name and monogram as its own header has
    /// them, and where it runs (the list's tag, "Main · This Mac"). The New Message page has its name only.
    /// The shown chat's settings open from the title while a frame hides the chat's own pill.
    func frameTitle() -> HomeFrameTitle? {
        if composing {
            let name = HomeConversationStrings.newMessage.trimmingCharacters(in: CharacterSet(charactersIn: "…."))
            return HomeFrameTitle(title: name)
        }
        guard let transcript = shownTranscript() else { return nil }
        transcript.frameNameAnchor = frameChoice == .messages ? nil : chatColumn.bar.titleView
        let id = transcript.conversationID
        let item = list.model.pinned.first { $0.id == id } ?? list.model.rows.first { $0.id == id }
        let name = transcript.shownTitle.isEmpty ? (item?.title ?? "") : transcript.shownTitle
        guard !name.isEmpty else { return nil }
        return HomeFrameTitle(title: name, subtitle: item?.listBadge, initials: transcript.shownInitials)
    }
}
