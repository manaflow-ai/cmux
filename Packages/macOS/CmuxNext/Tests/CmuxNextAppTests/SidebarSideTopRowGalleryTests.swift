import AppKit
@testable import CmuxNextApp
import CmuxNextDesign
@testable import CmuxNextSidebar
import Foundation
import Testing

/// The window's top row with the sidebar on the left and on the right, open, for the PR's before and after pictures
/// (the user, 2026-12-08: "these icons don't move to the right when I change the sidebar to right side"). Grey dots are
/// the traffic lights (the window draws those, not the root). Artifact `sidebar-side-top-row-gallery.tar`
/// (`CMUX_TEST_REQUIRE_GUI=1`).
@MainActor @Suite(.serialized) struct SidebarSideTopRowGalleryTests {
    static func render(_ root: WindowRootView, lights: CGRect, scale: CGFloat = 2) throws -> CGImage {
        for view in AANestedGroupsGalleryTests.all(root) { view.layoutSubtreeIfNeeded(); view.needsDisplay = true; view.displayIfNeeded() }
        CATransaction.flush()
        let crop = CGRect(x: 0, y: root.bounds.maxY - 56, width: root.bounds.width, height: 56)
        let rep = try #require(root.bitmapImageRepForCachingDisplay(in: crop))
        root.cacheDisplay(in: crop, to: rep)
        let shot = try #require(rep.cgImage)
        let width = Int(crop.width * scale), height = Int(crop.height * scale)
        let ctx = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                         space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(CGColor(gray: 0.12, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.interpolationQuality = .high
        ctx.draw(shot, in: CGRect(x: 0, y: 0, width: width, height: height))
        ctx.scaleBy(x: scale, y: scale)
        ctx.translateBy(x: -crop.minX, y: -crop.minY)
        let colors = [CGColor(red: 1, green: 0.37, blue: 0.34, alpha: 1), CGColor(red: 1, green: 0.74, blue: 0.18, alpha: 1),
                      CGColor(red: 0.16, green: 0.79, blue: 0.25, alpha: 1)]
        for i in 0..<3 {
            let d = min(12, lights.height), step = lights.width / 3
            ctx.setFillColor(colors[i])
            ctx.fillEllipse(in: CGRect(x: lights.minX + step * CGFloat(i) + (step - d) / 2, y: lights.midY - d / 2, width: d, height: d))
        }
        return try #require(ctx.makeImage())
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CMUX_TEST_REQUIRE_GUI"] == "1"))
    func renderTheTopRowOnEachSide() throws {
        let root = AANestedGroupsGalleryTests.packageRoot
        let out = root.appending(path: "sidebar-side-top-row-gallery")
        try? FileManager.default.removeItem(at: out)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        var measured = ""
        for side in [SidebarSide.left, .right] {
            _ = NSApplication.shared
            let view = WindowRootView(sidebar: SidebarContainerView(model: SidebarModel()))
            let window = NSWindow(contentRect: NSRect(x: -40_000, y: -40_000, width: 900, height: 360),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                  backing: .buffered, defer: false)
            defer { window.close() }
            window.isReleasedWhenClosed = false
            window.titlebarAppearsTransparent = true
            window.appearance = NSAppearance(named: .darkAqua)
            window.contentView = view
            view.sidebarSide = side
            view.needsLayout = true
            view.layoutSubtreeIfNeeded()
            let lights = view.convert(try #require(WindowTitlebar.trafficLightsFrame(in: window)), from: nil)
            try AAGroupHeaderDensityGalleryTests.write(try Self.render(view, lights: lights), to: out.appending(path: "\(side.rawValue).png"))
            let band = view.toolbarBand
            measured += "\(side.rawValue): lights \(lights) sidebar \(view.sidebar.frame) band \(band.frame) "
                + "toggle \(view.convert(band.sidebarToggle.bounds, from: band.sidebarToggle))\n"
        }
        print("sidebar-side-top-row: \(measured)")
        try measured.write(to: out.appending(path: "measurements.txt"), atomically: true, encoding: .utf8)
        let tar = Process(); tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar"); tar.currentDirectoryURL = root
        tar.arguments = ["cf", "sidebar-side-top-row-gallery.tar", "sidebar-side-top-row-gallery"]
        try tar.run(); tar.waitUntilExit(); #expect(tar.terminationStatus == 0)
    }
}
