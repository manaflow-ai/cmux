/// A server source with no local server behind it.
@MainActor
public final class NoLocalServerSource: ServerSource {
    public init() {}
    public func start(_ sink: @escaping @MainActor (ServerSourceEvent) -> Void) {}
    public func send(_ intent: ServerIntent) {}
    public func stop() {}
}
