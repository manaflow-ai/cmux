public import AppKit

/// A view that is not a text input but takes every key the person types while it has the keyboard: a
/// remote screen the person drives (the Chief's computer after Take Over). `ownsTypedText`
/// (CmuxNextFocusUI) counts it as a text input then, so a surface's primary input (Home's message box)
/// neither takes its printable keys nor pulls the keyboard away from it.
@MainActor
public protocol TypedKeysOwner: NSView {
    /// The person's keys go to this view now.
    var ownsTypedKeys: Bool { get }
}
