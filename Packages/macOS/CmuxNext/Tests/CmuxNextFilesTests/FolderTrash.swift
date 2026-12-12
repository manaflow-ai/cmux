import Foundation
@testable import CmuxNextFiles

/// The real operator, except that Move to Trash moves into a temp "Trash"
/// folder and Put Back moves each item back. A model test then never waits
/// on the system Trash, whose move hung in setattrlist on a CI runner's work
/// volume (job 150666008546), and leaves nothing in the person's Trash.
struct FolderTrash: FileOperating {
    let real = FileOperator()
    let bin = FileManager.default.temporaryDirectory
        .appendingPathComponent("trash-\(UUID().uuidString)", isDirectory: true)

    func rename(_ url: URL, to name: String) async throws -> URL { try await real.rename(url, to: name) }
    func newFolder(in folder: URL, named name: String) async throws -> URL { try await real.newFolder(in: folder, named: name) }
    func duplicate(_ urls: [URL]) async throws -> [URL] { try await real.duplicate(urls) }
    func trash(_ urls: [URL]) async throws -> [TrashedItem] {
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        return try urls.map { url in
            let target = bin.appendingPathComponent(UUID().uuidString + "-" + url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: target)
            return TrashedItem(original: url, trashed: target)
        }
    }
    func putBack(_ items: [TrashedItem]) async throws -> [URL] {
        try items.map { item in
            try FileManager.default.moveItem(at: item.trashed, to: item.original)
            return item.original
        }
    }
    func move(_ pairs: [(from: URL, to: URL)]) async throws { try await real.move(pairs) }
    func transfer(_ sources: [URL], to folder: URL, mode: TransferMode,
                  resolve: @escaping @Sendable (FileConflict) async -> ConflictAnswer) -> AsyncThrowingStream<TransferEvent, any Error> {
        real.transfer(sources, to: folder, mode: mode, resolve: resolve)
    }
    func makeLinks(_ urls: [URL], kind: LinkKind) async throws -> [URL] { try await real.makeLinks(urls, kind: kind) }
    func deleteImmediately(_ urls: [URL]) async throws { try await real.deleteImmediately(urls) }
    func compress(_ urls: [URL], archiveName: String) async throws -> URL { try await real.compress(urls, archiveName: archiveName) }
    func expand(_ archive: URL) async throws -> URL { try await real.expand(archive) }
}
