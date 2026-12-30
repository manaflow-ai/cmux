import CmuxNextCompat
import CmuxNextFiles
import CmuxNextPages
import CmuxNextSettings
import Foundation

extension FilePageProvider {
    func save(_ params: JSONValue) async throws -> JSONValue {
        let url = try path(params["path"])
        guard let file, canonical(url) == file else { throw PageError.invalidParams("path is not this page's file") }
        guard let text = params["text"]?.stringValue else { throw PageError.invalidParams("text is required") }
        let base: String?
        switch params["baseHash"] {
        case .string(let hash)?: base = hash
        case .null?, nil: base = nil
        default: throw PageError.invalidParams("baseHash must be a string or null")
        }
        guard !readOnlyDocuments.contains(file.path) else { throw PageError(code: kind.op("read_only"), message: file.path) }
        let workspace = inWorkspace(file)
        let result: FileSaveResult
        do {
            result = try await reportedEdits.covering { () async throws(FileSaveFailure) in try await files.save(text, to: file, baseHash: base, inWorkspace: workspace) }
        } catch .readOnly {
            throw PageError(code: kind.op("read_only"), message: file.path)
        } catch .conflict(let hash, let text) {
            throw PageError(code: kind.op("conflict"), message: file.path, details: ["hash": .string(hash), "text": .string(text)])
        } catch .deleted {
            throw PageError(code: kind.op("conflict"), message: file.path, details: ["hash": .null, "deleted": true])
        } catch .failed(let reason) {
            throw PageError(code: kind.op("save_failed"), message: reason, retryable: true)
        }
        // The quit documents and the omnibar's git state are this Mac's files.
        if files.isLocal { host?.saved(file, hash: result.hash) }
        return ["hash": .string(result.hash)]
    }

    func rename(_ params: JSONValue, host: any FilePageHosting, userGesture: Bool) async throws -> JSONValue {
        guard userGesture else { throw PageError(code: "cmux.page.gesture", message: "renaming needs a user gesture") }
        let url = try path(params["path"])
        guard files.isLocal, let file, canonical(url) == file, writable, !readOnlyDocuments.contains(file.path) else { throw PageError(code: kind.op("read_only"), message: url.path) }
        let destination: URL
        do { destination = try MarkdownFileRenamer.resolveDestination(for: file, requestedName: params["name"]?.stringValue ?? "") } catch .invalidName { throw PageError.invalidParams("invalid file name") } catch .notMarkdown(let n) { throw PageError(code: kind.op("not_markdown"), message: n) } catch { throw PageError.invalidParams("invalid file name") }
        if destination == file { return ["path": .string(file.path)] }
        let prevHash = watch?.knownHash; watch?.stop(); watch = nil
        do { try await MarkdownFileRenamer.rename(from: file, to: destination) } catch .alreadyExists(let n) { restartWatch(known: prevHash); throw PageError(code: kind.op("rename_exists"), message: n) } catch .failed(let m) { restartWatch(known: prevHash); throw PageError(code: kind.op("rename_failed"), message: m) } catch { restartWatch(known: prevHash); throw PageError.invalidParams("invalid file name") }
        guard !isClosed else { throw PageError.closed }
        let renamed = canonical(destination); self.file = renamed; documents.insert(renamed.path); granted.insert(renamed.path); shown.insert(renamed.path)
        restartWatch(known: prevHash); host.record(renamed); host.opened(renamed)
        return ["path": .string(renamed.path)]
    }

    /// `cmux.<page>.edited {path, text, baseHash}`: the tab's file was edited (the quit hook).
    func edited(_ params: JSONValue, host: any FilePageHosting) throws -> JSONValue {
        let url = try path(params["path"])
        guard let file, canonical(url) == file else { throw PageError.invalidParams("path is not this page's file") }
        guard let text = params["text"]?.stringValue else { throw PageError.invalidParams("text is required") }
        reportedEdits.reported()
        // Crash drafts are keyed by this Mac's paths (FilePageRecovery): none for another machine's file.
        guard files.isLocal else { return ["recovery": "invalidID"] }
        host.read(text, of: file) // a typed title renames the tab as a page's document.title does
        let accepted = host.edited(file, text: text, baseHash: params["baseHash"]?.stringValue, writable: writable)
        return ["recovery": .string(accepted.rawValue)]
    }
}
