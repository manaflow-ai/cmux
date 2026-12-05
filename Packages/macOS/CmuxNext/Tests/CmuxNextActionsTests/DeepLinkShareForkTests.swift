import CmuxNextActions
import Foundation
import Testing

/// A guest's `cmux://share-fork?…` link goes to acpmux to land as a new chat; nothing else does.
struct DeepLinkShareForkTests {
    @Test(arguments: [
        "cmux://share-fork?origin=https%3A%2F%2Fshare.cmux.dev&share=s&fork=f&claim=c",
        "cmux-dev-tag://share-fork?origin=o&share=s&fork=f&claim=c",
        "CMUX://Share-Fork/?share=s",
    ])
    func aForkLinkInEitherSchemeIsAFork(_ text: String) {
        #expect(DeepLink.isShareFork(URL(string: text)!, linkScheme: "cmux-dev-tag"))
    }

    @Test(arguments: [
        "cmux://share?share=s",
        "cmux://session/s",
        "cmux-dev-other://share-fork?share=s",
        "https://share-fork/?share=s",
    ])
    func anotherHostOrSchemeIsNot(_ text: String) {
        #expect(!DeepLink.isShareFork(URL(string: text)!, linkScheme: "cmux-dev-tag"))
    }
}
