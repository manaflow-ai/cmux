import Foundation
import Testing
@testable import CmuxNextPages

@Suite("Precompiled regex parity for Pages")
struct PageTabDocumentTitleRegexParityTests {
    @Test("DocumentTitleRule strips closing hashes and cleans inline markdown")
    func markdownTitleCleaning() {
        let doc = "# Hello [a **bold** link](https://example.com) and `code` and <span>HTML</span> and \\#escaped ###   \nBody"
        #expect(DocumentTitleRule.heading(in: doc) == "Hello a bold link and code and HTML and #escaped")
        #expect(DocumentTitleRule.clean("Plain *italic* and __strong__ ![alt](img.png)") == "Plain italic and strong alt")
        #expect(DocumentTitleRule.heading(in: "# Only hashes ###") == "Only hashes")
        #expect(DocumentTitleRule.heading(in: "# C#") == "C#")
    }

    @Test("PageSchemeHandler validates plain MIME types with optional charset")
    func mimeTypeValidation() {
        #expect(PageSchemeHandler.validMIMEType("text/html") == "text/html")
        #expect(PageSchemeHandler.validMIMEType("text/javascript; charset=utf-8") == "text/javascript; charset=utf-8")
        #expect(PageSchemeHandler.validMIMEType("application/vnd.api+json;charset=UTF-8") == "application/vnd.api+json;charset=UTF-8")
        #expect(PageSchemeHandler.validMIMEType("text/html\r\nX-Injected: 1") == nil)
        #expect(PageSchemeHandler.validMIMEType("not-a-mime") == nil)
    }

    @Test("DocumentTitleRule.fileName matches NSString.lastPathComponent across edge cases")
    func fileNameMatchesNSStringLastPathComponent() {
        let cases = [
            "",
            "/",
            "///",
            "/README.md",
            "/Users/leo/Projects/cmux/README.md",
            "/Users/leo/Projects/cmux/docs/",
            "/Users/leo/Projects/cmux/docs///",
            "relative.swift",
            "folder/sub/file.test.ts",
            "/Users/leo/café/日本語ドキュメント.md",
            "/Users/leo/path with spaces/notes (1).md/",
            ".",
            "..",
            "/a/b/.",
        ]
        for path in cases {
            let expectedNS = (path as NSString).lastPathComponent
            let expected = expectedNS.isEmpty ? path : expectedNS
            #expect(DocumentTitleRule.fileName(path) == expected, "mismatch for path: \(path)")
        }
    }

    @Test("DocumentTitleRule.disambiguated distinguishes nested paths")
    func disambiguatedDistinguishesNestedFolders() {
        let a = "/repo/apps/web/README.md"
        let b = "/repo/apps/ios/README.md"
        let c = "/other/apps/web/README.md"
        #expect(DocumentTitleRule.disambiguated("README.md", path: a, among: [a, b]) == "README.md — web")
        #expect(DocumentTitleRule.disambiguated("README.md", path: a, among: [a, b, c]) == "README.md — repo/apps/web")
        #expect(DocumentTitleRule.disambiguated("README.md", path: a, among: [a]) == "README.md")
    }
}
