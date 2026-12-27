import AppKit
@testable import CmuxNextAgentPane
import Foundation
import Testing

@MainActor
struct NativeNewTabRowSymbolCacheTests {
    @Test func placeholderSymbolsReuseCachedImagesAcrossRows() throws {
        let cache = NSCache<NSString, NSImage>()
        let first = try #require(NativeNewTabRowView.placeholder(for: "globe", cache: cache))
        let second = try #require(NativeNewTabRowView.placeholder(for: "globe", cache: cache))
        #expect(first === second)

        let other = try #require(NativeNewTabRowView.placeholder(for: "terminal", cache: cache))
        #expect(other !== first)
    }
}
