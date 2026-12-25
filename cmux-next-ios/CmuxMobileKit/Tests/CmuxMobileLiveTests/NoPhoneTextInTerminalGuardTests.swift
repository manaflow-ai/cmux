import Foundation
import Testing

/// Aziz, 2026-12-17: "the iOS app must never write anything into terminal output. The phone shows
/// only what the Mac terminal shows." The session used to write its own lines into the stream the
/// screen draws ("[Detached: network]", "[The terminal's process exited (code 0)]", "[This terminal
/// is no longer open on the Mac]"): they read as the program's output, stayed in the scrollback, and
/// were not on the Mac. Status goes to the page's top toast (`TerminalModel.pageNotice`) instead.
///
/// This guard reads the app's terminal sources and fails on any screen event made from the phone's
/// own text. The only `.output(Data(…))` allowed decodes the Mac's bytes (`base64Encoded`,
/// `cmuxTUIBase64`). Stand-ins for a Mac (mocks, fakes, demos, benches) are its output by design.
@Suite struct NoPhoneTextInTerminalGuardTests {
    /// The modules whose code feeds a terminal's screen.
    static let modules = ["CmuxMobileLive", "CmuxMobileTerminal", "CmuxMobileShell", "CmuxMobileWorkspaces"]
    /// Files that stand in for a Mac's terminal: their bytes are the "Mac's" output.
    static let standInMarks = ["Mock", "Fake", "Demo", "Bench"]

    /// What injecting the phone's text into the stream looks like.
    static let injection = try! NSRegularExpression(pattern: #"""
        emitText\(|\.output\(\s*Data\((?!\s*(base64Encoded|cmuxTUIBase64)\s*:)|\.output\(\s*"[^"]*"\.(utf8|data)|\.output\([^)]*\.data\(using:
        """#)

    static func violations(in code: String) -> [String] {
        code.split(separator: "\n").compactMap { line in
            let text = String(line)
            guard !text.trimmingCharacters(in: .whitespaces).hasPrefix("//") else { return nil }
            let range = NSRange(text.startIndex..., in: text)
            return injection.firstMatch(in: text, range: range) == nil ? nil : text.trimmingCharacters(in: .whitespaces)
        }
    }

    static func sourcesRoot() throws -> URL {
        var root = URL(fileURLWithPath: #filePath)
        while !FileManager.default.fileExists(atPath: root.appendingPathComponent("Sources/CmuxMobileTerminal").path) {
            let parent = root.deletingLastPathComponent()
            try #require(parent.path != root.path, "no Sources/CmuxMobileTerminal above \(#filePath)")
            root = parent
        }
        return root.appendingPathComponent("Sources")
    }

    @Test func theGuardCatchesTheLinesItForbids() {
        // The session's old lines, and the shapes a new one would take.
        #expect(!Self.violations(in: #"        emitText("\r\n\u{1B}[2m[Detached]\u{1B}[0m\r\n")"#).isEmpty)
        #expect(!Self.violations(in: "        handler?(.output(Data(text.utf8)))").isEmpty)
        #expect(!Self.violations(in: #"        handler?(.output(Data("Reconnecting…".utf8)))"#).isEmpty)
        #expect(!Self.violations(in: #"        show(.output("[exited]".data(using: .utf8)!))"#).isEmpty)
        // The Mac's bytes, and the event passed along, are fine.
        #expect(Self.violations(in: "        out.append(.output(Data(base64Encoded: chunk)!))").isEmpty)
        #expect(Self.violations(in: "        attachment.yield(.output(Data(cmuxTUIBase64: event.data)))").isEmpty)
        #expect(Self.violations(in: "        case .output(let data): show(.output(data))").isEmpty)
        #expect(Self.violations(in: "        // handler?(.output(Data(text.utf8))) was the old way").isEmpty)
    }

    @Test func noAppCodeWritesThePhonesTextIntoATerminal() throws {
        let root = try Self.sourcesRoot()
        var read = 0
        var found: [String] = []
        for module in Self.modules {
            let dir = root.appendingPathComponent(module)
            guard let walk = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil) else { continue }
            for case let url as URL in walk where url.pathExtension == "swift" {
                let name = url.lastPathComponent
                guard !Self.standInMarks.contains(where: { name.contains($0) }) else { continue }
                read += 1
                let code = try String(contentsOf: url, encoding: .utf8)
                found += Self.violations(in: code).map { "\(module)/\(name): \($0)" }
            }
        }
        #expect(read > 100, "the guard reads the terminal sources (\(read) files)")
        #expect(found.isEmpty, "app code writes its own text into a terminal; say it in the page's top toast instead: \(found)")
    }
}
