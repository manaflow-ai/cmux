import AppKit
@testable import CmuxNextBrowser
import CmuxNextDesign
import CmuxNextTestSupport
import Testing

/// Lucas 2026-12-05, of the Annotate Page pointer and the bookmark star at the address bar's end: "we should also
/// make the icons closer together". Measured in the app at 2x at Default: the two inks stood 15.5 pt apart, two 28 pt
/// plates with the stack's 4 pt between them. Then, of plates that overlapped: "they are literally inside each other".
/// The plate keeps its gap to the bar's top and bottom on a bar a tab tall (24 pt at Default), with 2 pt between the
/// two plates: 9.75 pt between the inks.
@MainActor @Suite(.serialized, .closesItsWindows) struct OmnibarPointerStarGapTests {
    /// Default's 28 pt plate is for its own 34 pt bar: 3 pt from the bar's top and bottom. A bar a tab tall keeps the gap.
    @Test func aDensitysPlateShrinksWithABarShorterThanItsOwn() {
        let tokens = DensityPreset.cozy.tokens
        #expect(OmnibarMetrics(tokens: tokens).starPlateSize == 28, "on the density's own 34 pt bar")
        #expect(OmnibarMetrics(tokens: tokens, height: 30).starPlateSize == 24, "on a 30 pt bar, a tab tall")
        #expect(OmnibarMetrics(tokens: tokens, height: 40).starPlateSize == 28, "a taller bar keeps the density's plate")
        #expect(OmnibarMetrics(tokens: DensityPreset.compact.tokens, height: 28).starPlateSize == 24, "Compact has no plate of its own: Helium's")
    }

    @Test func theStackPutsTheStarTwoPointsAfterThePointersPlateAndKeepsItsOtherGaps() throws {
        let (badge, pointer, star) = (NSView(), AnnotatePageButton(), NSView())
        for view in [badge, star] {
            view.translatesAutoresizingMaskIntoConstraints = false
            view.widthAnchor.constraint(equalToConstant: 28).isActive = true
        }
        let stack = NSStackView(views: [badge, pointer, star])
        stack.spacing = 4
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 60), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView?.addSubview(stack)
        stack.frame.size = stack.fittingSize
        stack.layoutSubtreeIfNeeded()
        #expect(pointer.frame.minX - badge.frame.maxX == 4, "the stack's own spacing before the pointer")
        #expect(star.frame.minX - pointer.frame.maxX == 2, "the two plates never overlap")
        #expect(AnnotatePageButton.spacing(after: pointer, in: stack) == 2)
        #expect(AnnotatePageButton.spacing(after: badge, in: stack) == 4)
    }
}
