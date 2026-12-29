import AppKit
@testable import CmuxNextTerminal
import Testing

@MainActor @Suite struct TerminalConnectedDevicesViewCacheTests {
    @Test func cachesFittingHeightAndSymbolLookupsAcrossRebuilds() {
        let view = TerminalConnectedDevicesView()
        var heightMeasures = 0
        var symbolLookups: [String] = []
        view.onMeasureFittingHeight = { heightMeasures += 1 }
        view.resolveSymbol = { name, _ in
            symbolLookups.append(name)
            return NSImage(size: NSSize(width: 14, height: 14))
        }

        let modes = [
            TerminalConnectedDevicesView.Mode(value: "smallest", title: "Smallest"),
            TerminalConnectedDevicesView.Mode(value: "priority", title: "Priority"),
        ]
        let mac = TerminalSizeSharing.Device(
            id: "d1", name: "MacBook Pro", kind: "mac", symbol: "laptopcomputer",
            deviceID: "dev-mac", viewport: TerminalGridSize(columns: 120, rows: 40),
            setsSize: true, isThisView: true, isThisMac: true
        )
        let phone = TerminalSizeSharing.Device(
            id: "d2", name: "iPhone", kind: "iphone", symbol: "iphone",
            deviceID: "dev-phone", viewport: TerminalGridSize(columns: 60, rows: 30),
            setsSize: false, isThisView: false, isThisMac: false
        )
        let sharing = TerminalSizeSharing(grid: TerminalGridSize(columns: 120, rows: 40), reason: nil, mode: "smallest", devices: [mac, phone])

        let content1 = TerminalConnectedDevicesView.Content(sharing: sharing, modes: modes, mode: "smallest", order: [])
        view.show(content1)
        let firstHeight = view.fittingHeight()
        #expect(heightMeasures == 1)
        #expect(symbolLookups == ["laptopcomputer", "iphone"])

        // Repeated fittingHeight() for unchanged content hits cache.
        #expect(view.fittingHeight() == firstHeight)
        #expect(view.fittingHeight() == firstHeight)
        #expect(heightMeasures == 1)

        // Switching mode rebuilds rows and invalidates fittingHeight, while reusing cached device symbols.
        let content2 = TerminalConnectedDevicesView.Content(sharing: sharing, modes: modes, mode: "priority", order: ["device:dev-mac", "device:dev-phone"])
        view.show(content2)
        _ = view.fittingHeight()
        #expect(heightMeasures == 2)
        #expect(symbolLookups.filter { $0 == "laptopcomputer" }.count == 1)
        #expect(symbolLookups.filter { $0 == "iphone" }.count == 1)
        #expect(symbolLookups.filter { $0 == "chevron.up" }.count == 1)
        #expect(symbolLookups.filter { $0 == "chevron.down" }.count == 1)
    }
}
