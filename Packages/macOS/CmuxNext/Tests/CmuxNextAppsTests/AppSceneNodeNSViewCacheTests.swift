import AppKit
@testable import CmuxNextApps
import Testing

@MainActor
struct AppSceneNodeNSViewCacheTests {
    @Test func cachesPaddingAndSkipsUnchangedChildrenSync() {
        let initial = AppSceneNode(type: .vStack, props: [
            "padding": .number(12),
            "help": .string("Container"),
        ])
        let parent = AppSceneNodeNSView(id: "parent", node: initial)
        #expect(parent.padding.top == 12)
        #expect(parent.padding.left == 12)
        #expect(parent.paddingResolveCount == 1)

        // Configure with unchanged padding keeps cachedPadding after first configure.
        parent.configure(initial)
        let afterFirst = parent.paddingResolveCount
        parent.configure(AppSceneNode(type: .vStack, props: [
            "padding": .number(12),
            "help": .string("Container"),
            "opacity": .number(0.9),
        ]))
        #expect(parent.paddingResolveCount == afterFirst)

        // Changing paddingHorizontal invalidates cachedPadding.
        parent.configure(AppSceneNode(type: .vStack, props: [
            "padding": .number(12),
            "paddingHorizontal": .number(20),
        ]))
        #expect(parent.padding.left == 20)
        #expect(parent.padding.right == 20)
        #expect(parent.padding.top == 12)
        #expect(parent.paddingResolveCount == afterFirst + 1)

        // setChildren with identical child identity order is a no-op.
        let childA = AppSceneNodeNSView(id: "a", node: AppSceneNode(type: .text, props: ["text": .string("A")]))
        let childB = AppSceneNodeNSView(id: "b", node: AppSceneNode(type: .text, props: ["text": .string("B")]))
        parent.setChildren([childA, childB])
        #expect(parent.childrenSyncCount == 1)
        parent.setChildren([childA, childB])
        #expect(parent.childrenSyncCount == 1)

        // Reordering invalidates and syncs children.
        parent.setChildren([childB, childA])
        #expect(parent.childrenSyncCount == 2)
    }
}
