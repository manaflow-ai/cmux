import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextTabs
import CmuxNextTestSupport
import Foundation
import Testing

/// Shots of the Tab Bar Playground's Tab Colors page (Lawrence 2026-12-04, "we need to come up with better designs for
/// tab/workspace colors, show me many variations and i will pick the best one"): the real strip in every
/// ``ColorStyle``, a pinned tab and tabs in each palette color with one selected and one unread, dark and light,
/// written as `NN-<appearance>.png` with `variants.tsv` naming each. `CMUX_TEST_REQUIRE_GUI=1`; bundled to
/// `tab-color-gallery.tar` for `cmux-ci run --artifact`.
@MainActor @Suite(.serialized, .closesItsWindows) struct AATabColorGalleryTests {
    static let tabCount = 8

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CMUX_TEST_REQUIRE_GUI"] == "1"))
    func renderGallery() throws {
        _ = NSApplication.shared
        let root = AANestedGroupsGalleryTests.packageRoot
        let out = root.appending(path: "tab-color-gallery")
        try? FileManager.default.removeItem(at: out)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let variants = TabColorPlaygroundVariants().all
        #expect(variants.count == ColorStyle.allCases.count)
        var names = ["index\tvariant"]
        for (index, variant) in variants.enumerated() { names.append(String(format: "%02d", index) + "\t" + variant.name) }
        for dark in [true, false] {
            for (index, variant) in variants.enumerated() {
                let image = try AACrowdedAgentTabsGalleryTests.render(variant, dark: dark, tabCount: Self.tabCount)
                try AAGroupHeaderDensityGalleryTests.write(image, to: out.appending(path: String(format: "%02d-%@.png", index,
                                                                                                dark ? "dark" : "light")))
            }
        }
        try (names.joined(separator: "\n") + "\n").write(to: out.appending(path: "variants.tsv"), atomically: true, encoding: .utf8)
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.currentDirectoryURL = root
        tar.arguments = ["cf", "tab-color-gallery.tar", "tab-color-gallery"]
        try tar.run()
        tar.waitUntilExit()
        #expect(tar.terminationStatus == 0)
    }
}
