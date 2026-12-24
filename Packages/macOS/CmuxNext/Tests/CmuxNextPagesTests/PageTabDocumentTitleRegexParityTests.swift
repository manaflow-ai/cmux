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
}
