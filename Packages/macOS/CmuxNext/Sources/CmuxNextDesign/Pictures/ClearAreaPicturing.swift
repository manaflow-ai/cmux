public import CoreGraphics

/// A view that can picture what it draws now with its clear areas kept clear (a web page over the window's
/// backdrop): the sidebar's Updated card keeps its page's picture for the next launch's first frame.
@MainActor
public protocol ClearAreaPicturing: AnyObject {
    /// The picture at the view's size; nil when there is none.
    func clearAreaPicture() async -> CGImage?
}
