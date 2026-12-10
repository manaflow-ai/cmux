import CmuxNextCompat
public import Foundation

/// Errors thrown while renaming a local markdown file in place.
public enum MarkdownRenameError: Error, Sendable {
    case invalidName
    case notMarkdown(String)
    case alreadyExists(String)
    case failed(String)
}

/// Validates and performs an in-folder rename for a local markdown document off the main actor.
public struct MarkdownFileRenamer {
    public init() {}
    public static func resolveDestination(for source: URL, requestedName: String) throws(MarkdownRenameError) -> URL {
        let rawName = requestedName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawName.isEmpty,
              rawName != ".",
              rawName != "..",
              !rawName.contains("/"),
              !rawName.contains(":"),
              !rawName.contains("\u{0}") else {
            throw .invalidName
        }
        let currentExt = (source.path as NSString).pathExtension
        let requestedExt = (rawName as NSString).pathExtension
        let finalName = requestedExt.isEmpty && !currentExt.isEmpty ? "\(rawName).\(currentExt)" : rawName
        let destination = source.deletingLastPathComponent().appendingPathComponent(finalName, isDirectory: false).standardizedFileURL
        guard FileOpenKind(fileName: finalName, isDirectory: false, isPackage: false) == .markdown else {
            throw .notMarkdown(finalName)
        }
        return destination
    }

    @concurrent public static func rename(from source: URL, to destination: URL) async throws(MarkdownRenameError) {
        if destination == source { return }
        if FileManager.checked.fileExists(atPath: destination.path) {
            throw .alreadyExists((destination.path as NSString).lastPathComponent)
        }
        do {
            try FileManager.checked.moveItem(at: source, to: destination)
        } catch {
            throw .failed(error.localizedDescription)
        }
    }
}
