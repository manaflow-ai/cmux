import SwiftUI

/// A body of its own for `content`: what it reads of an observable object runs this view again,
/// not the view that wrote the closure (`chat.composerBody` at `scoped`: the composer's trailing
/// controls and its resting label).
struct ChatObservedScope<Content: View>: View {
    @ViewBuilder var content: () -> Content
    var body: some View { content() }
}

#if DEBUG
/// Which of a body's inputs changed since it last ran, as `NAME.cause.INPUT` counts (the stream
/// bench's turn traces list them by time). `none`: nothing the body names changed, so its parent
/// made the view again or an input it does not name moved. Give it only values the body reads
/// anyway: a read here is one more thing that runs the body. DEBUG builds only.
@MainActor
public final class ChatBodyCause {
    private var last: [(String, AnyHashable)] = []

    public init() {}

    /// One input by name.
    public static func input<Value: Hashable>(_ name: String, _ value: Value) -> (String, AnyHashable) { (name, AnyHashable(value)) }

    public func note(_ body: String, _ inputs: [(String, AnyHashable)]) {
        defer { last = inputs }
        guard !last.isEmpty else { return ChatPerfSignal.count("\(body).cause.first") }
        var changed = false
        for (new, old) in zip(inputs, last) where new.0 != old.0 || new.1 != old.1 {
            changed = true
            ChatPerfSignal.count("\(body).cause.\(new.0)")
        }
        if !changed { ChatPerfSignal.count("\(body).cause.none") }
    }
}
#endif
