import AppKit
import CmuxNextActions
@testable import CmuxNextSettings
import Testing

@MainActor
@Suite struct ComputerUseStatusItemSymbolCacheTests {
    @MainActor
    private final class StubHost: MenuBarExtraHost {
        var menuBarAccount: MenuBarMenuState.Account?
        var menuBarSignInBackend: String?
        var menuBarAvatar: NSImage?
        var menuBarAgentsWorking = 0
        var menuBarAgentsNeedingInput = 0
        var menuBarUpdateReady = false
        var menuBarShowsGlobalKey = false
        var menuBarComputerUseAvailable = true
        var menuBarComputerUseSessions: [MenuBarMenuState.ComputerUse.Session] = []
        var menuBarUnread: [MenuBarMenuState.Chat] = []
        var menuBarRunning: [MenuBarMenuState.Chat] = []
        func menuBarChatImage(_ chat: MenuBarMenuState.Chat) -> NSImage? { nil }
        func menuBarOpenChat(_ id: String) {}
        func menuBarResumeComputerUse(_ session: String) {}
        func menuBarShowComputerUseCursor(_ session: String) {}
    }

    @Test func menuRefreshesReuseCachedSymbolsAndRetryNilMisses() {
        _ = NSApplication.shared
        let host = StubHost()
        host.menuBarComputerUseSessions = [
            .init(id: "s1", agent: "Claude", appName: "Notes", bundleID: "com.apple.Notes", acting: true, stopped: false),
        ]
        let commands = MenuBarCommandTarget { _ in }
        let status = ComputerUseStatusItem(
            registry: ActionRegistry.standard(),
            icon: NSImage(size: NSSize(width: 16, height: 16)),
            host: host,
            commands: commands,
            floatingPreview: { nil }
        )

        var resolvedKeys: [String] = []
        var allowResolve = false
        status.resolveSymbol = { name, _, label in
            resolvedKeys.append("\(name)|\(label)")
            return allowResolve ? NSImage(size: NSSize(width: 14, height: 14)) : nil
        }

        // Nil misses are never cached.
        #expect(status.symbol("missing", label: "Missing") == nil)
        #expect(status.symbol("missing", label: "Missing") == nil)
        #expect(resolvedKeys.count == 2)

        // Populating the menu twice reuses all cached SF Symbols on the second refresh.
        allowResolve = true
        resolvedKeys.removeAll()
        let menu = NSMenu()
        status.menuNeedsUpdate(menu)
        let firstPassCount = resolvedKeys.count
        #expect(firstPassCount > 0)

        status.menuNeedsUpdate(menu)
        #expect(resolvedKeys.count == firstPassCount)
    }
}
