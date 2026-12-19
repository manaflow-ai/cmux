/// A render and the external state keys actually read while producing it.
public struct SidebarRenderResult: Sendable {
    public let node: RenderNode?
    /// `nil` means a legacy interpreter did not supply dependency metadata.
    /// Consumers must retain clock updates in that case; an empty set means
    /// the render is known not to depend on any external data.
    public let readDataKeys: Set<String>?

    public init(node: RenderNode?, readDataKeys: Set<String>? = nil) {
        self.node = node
        self.readDataKeys = readDataKeys
    }

    public var readsClock: Bool { readDataKeys?.contains("clock") ?? true }
}
