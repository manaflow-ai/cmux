import CmuxNextControl
import Testing

/// Which page operations render a page no window shows off screen first. A saved-login fill
/// runs its probe and fill script in an isolated world on the page's document, so it needs the
/// page rendered like any other page script.
@Suite struct BrowserPageOperationDocumentTests {
    @Test(arguments: [
        BrowserPageOperation.evaluate("1"),
        .evaluateAsync("return 1"),
        .evaluateIsolated("1"),
        .reload,
    ])
    func pageScriptsActOnTheDocument(_ operation: BrowserPageOperation) {
        #expect(operation.actsOnDocument, "\(operation) runs on the page's document")
    }

    @Test(arguments: [BrowserPageOperation.state, .cookies(.list)])
    func recordAndStoreReadsDoNotActOnTheDocument(_ operation: BrowserPageOperation) {
        #expect(!operation.actsOnDocument)
    }
}
