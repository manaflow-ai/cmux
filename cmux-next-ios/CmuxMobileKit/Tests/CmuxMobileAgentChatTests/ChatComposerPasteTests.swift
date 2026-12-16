#if os(iOS)
import Foundation
import SwiftUI
import Testing
import UniformTypeIdentifiers
@testable import CmuxMobileAgentChat

/// A Files paste can outlive the gesture. Exercise the real item provider
/// handoff, including what is visible before the first await.
@MainActor
@Suite struct ChatComposerPasteTests {
    private final class Draft {
        var attachments: [AgentAttachment] = []
    }

    private func composer() -> ChatComposer {
        let draft = Draft()
        let store = AgentChatStore(source: SmoothChatTests.Silent())
        return ChatComposer(
            store: store,
            text: .constant("With these files"),
            attachments: Binding(get: { draft.attachments }, set: { draft.attachments = $0 }),
            focus: .constant(true),
            collapsible: false)
    }

    private func provider(_ name: String, bytes: String?) -> NSItemProvider {
        let item = NSItemProvider()
        item.suggestedName = name
        item.registerFileRepresentation(forTypeIdentifier: UTType.pdf.identifier, fileOptions: [], visibility: .all) { done in
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".pdf")
            guard let bytes else {
                done(nil, false, CocoaError(.fileReadUnknown))
                return nil
            }
            do {
                try Data(bytes.utf8).write(to: url)
                defer { try? FileManager.default.removeItem(at: url) }
                done(url, false, nil)
            } catch {
                done(nil, false, error)
            }
            return nil
        }
        return item
    }

    @Test func pasteHoldsSendImmediatelyAndFillsTheSameChipsInOrder() async {
        let view = composer()
        let read = view.pasteFiles([provider("first", bytes: "one"), provider("second.pdf", bytes: "two")])
        let ids = view.attachments.map(\.id)
        #expect(view.store.uploads.blocksSend)
        #expect(view.attachments.map(\.name) == ["first.pdf", "second.pdf"])
        #expect(view.attachments.allSatisfy { $0.data == nil })
        await read.value
        defer {
            for url in view.attachments.compactMap(\.fileURL) {
                try? FileManager.default.removeItem(at: url)
            }
        }
        #expect(view.attachments.map(\.id) == ids)
        #expect(view.attachments.compactMap(\.data) == [Data("one".utf8), Data("two".utf8)])
        #expect(!view.store.uploads.blocksSend)
        #expect(view.store.clientError == nil)
    }

    @Test func cancelWhileReadingDoesNotLeaveAnEmptyRetryOrReviveTheChip() async throws {
        let view = composer()
        let read = view.pasteFiles([provider("cancel", bytes: nil)])
        let id = try #require(view.attachments.first?.id)
        view.cancelUpload(id)
        #expect(!view.store.uploads.blocksSend)
        #expect(view.attachments.isEmpty)
        await read.value
        #expect(view.store.uploads.phase(id) == nil)
        #expect(view.attachments.isEmpty)
        #expect(view.store.clientError == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func lateFailureCannotDisturbAnotherPasteOfTheSameFile() async throws {
        let view = composer()
        let provider = NSItemProvider()
        provider.suggestedName = "notes.pdf"
        let (reads, callback) = AsyncStream<@Sendable () -> Void>.makeStream()
        provider.registerFileRepresentation(forTypeIdentifier: UTType.pdf.identifier, fileOptions: [], visibility: .all) { done in
            callback.yield { done(nil, false, CocoaError(.fileReadUnknown)) }
            callback.finish()
            return nil
        }
        let read = view.pasteFiles([provider])
        let first = try #require(view.attachments.first?.id)
        var iterator = reads.makeAsyncIterator()
        let fail = await iterator.next()
        view.cancelUpload(first)
        let replacement = view.pasteFiles([self.provider("notes.pdf", bytes: "replacement")])
        fail?()
        await read.value
        await replacement.value
        let file = try #require(view.attachments.first)
        defer { if let url = file.fileURL { try? FileManager.default.removeItem(at: url) } }
        #expect(fail != nil)
        #expect(view.attachments.count == 1)
        #expect(file.id != first)
        #expect(file.data == Data("replacement".utf8))
        #expect(!view.store.uploads.blocksSend)
        #expect(view.store.clientError == nil)
    }

    @Test func unreadableFileReleasesTheDraftAndReportsItsName() async {
        let view = composer()
        await view.pasteFiles([provider("broken.pdf", bytes: nil)]).value
        #expect(view.attachments.isEmpty)
        #expect(!view.store.uploads.blocksSend)
        #expect(view.store.clientError?.contains("broken.pdf") == true)
    }
}
#endif
