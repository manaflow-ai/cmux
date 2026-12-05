import AppKit
@testable import CmuxNextPalette
import CmuxNextTestSupport
import Testing

/// "BUT I TOLD YOU ALL TO DO THOSE THE COMBINATIONS" (Leo): the start-matrix probe could not press the Add project
/// palette's Git URL row, a table cell with no accessibility element or press. Every enabled palette row is a
/// pressable accessibility button that runs the row, and a disabled one refuses.
@MainActor
@Suite(.closesItsWindows)
struct PaletteRowAccessibilityTests {
    @Test func everyRowIsAPressableButtonThatActivatesItself() throws {
        let (list, table, window) = try PaletteRowsKeptTests.host()
        _ = window
        let titles = ["GitHub repository", "Folder on a Cloud machine", "Git URL", "Empty project"]
        let rows = titles.enumerated().map { PaletteRowsKeptTests.row("r\($0.offset)", $0.element) }
        list.setSections([PaletteResultSection(section: PaletteSection(id: "s", title: "", order: 0), rows: rows)])
        var activated: [String] = []
        list.onActivate = { activated.append($0) }
        PaletteRowsKeptTests.settle(list)
        for (index, title) in titles.enumerated() {
            let cell = try #require(table.view(atColumn: 0, row: index, makeIfNecessary: false) as? PaletteRowCell)
            #expect(cell.isAccessibilityElement())
            #expect(cell.accessibilityRole() == .button)
            #expect(cell.accessibilityLabel() == title)
            #expect(cell.accessibilityPerformPress())
        }
        #expect(activated == ["r0", "r1", "r2", "r3"])
    }

    @Test func aDisabledRowRefusesThePress() throws {
        let cell = PaletteRowCell(frame: NSRect(x: 0, y: 0, width: 400, height: 32))
        var ran = false
        cell.onPress = { ran = true }
        cell.configure(PaletteRowsKeptTests.row("x", "Off", isEnabled: false), isSelected: false)
        #expect(!cell.accessibilityPerformPress())
        #expect(!ran)
    }
}
