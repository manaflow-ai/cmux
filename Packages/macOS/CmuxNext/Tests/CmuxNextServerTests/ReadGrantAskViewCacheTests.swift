import AppKit
@testable import CmuxNextServer
import Testing

@MainActor
@Suite(.serialized)
struct ReadGrantAskViewCacheTests {
    @Test func rebuildSkipsRedrawWhenSpecIsUnchangedAndInvalidatesOnNewAsk() async {
        var asks: [ReadGrantAsk] = [
            ReadGrantAsk(id: "a1", kind: .read, machine: "vm-1", name: "cloud-a",
                         action: "read", folder: "/Users/p/Projects/app", at: 10),
        ]
        let model = ReadGrantAskModel(services: ReadGrantAskServices(
            asks: { asks },
            answer: { _, _ in true },
            confirmOwner: { _ in .confirmed }
        ))
        await model.refresh()

        let view = ReadGrantAskView(model: model)
        #expect(view.drawCount == 1)
        #expect(view.enabledWriteCount == 1)

        // Repeat rebuild with identical ask and writing state skips card teardown/redraw.
        view.rebuild()
        #expect(view.drawCount == 1)
        #expect(view.enabledWriteCount == 1)

        // Switching to a different ask changes the dialog spec and redraws once.
        asks = [
            ReadGrantAsk(id: "a2", kind: .owner, machine: "vm-2", name: "cloud-b",
                         action: "exec", folder: "/Users/p/.ssh", paths: ["/Users/p/.ssh/id_ed25519"], at: 20),
        ]
        await model.refresh()
        view.rebuild()
        #expect(view.drawCount == 2)
        view.rebuild()
        #expect(view.drawCount == 2)
    }
}
