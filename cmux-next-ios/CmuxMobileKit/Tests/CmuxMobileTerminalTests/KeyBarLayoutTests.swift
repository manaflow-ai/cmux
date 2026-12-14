import Foundation
import Testing
@testable import CmuxMobileTerminal

/// Customize Keys: the stored row, the catalog and custom keys' keystrokes.
@Suite struct KeyBarLayoutTests {
    @Test func nothingStoredIsTheStandardRow() {
        #expect(KeyBarLayout.decoded(nil) == .standard)
        #expect(KeyBarLayout.decoded(Data("not json".utf8)) == .standard)
        #expect(KeyBarLayout.decoded(Data(#"{"version":9,"keys":["tab"]}"#.utf8)) == .standard)
    }

    @Test func aRowRoundTripsWithItsCustomKeys() {
        let custom = KeyBarCustomKey(title: "tmux", kind: .keys, value: "ctrl+b c")
        let layout = KeyBarLayout(keys: [.escape, .function(5), .chord("r"), .custom(custom), .symbol("~"), .launcher(.claude)])
        #expect(KeyBarLayout.decoded(layout.encoded()) == layout)
    }

    @Test func unknownRepeatedAndPinnedKeysAreDropped() {
        let data = Data(#"{"version":1,"keys":["tab","no-such-key","tab","composer","escape"]}"#.utf8)
        #expect(KeyBarLayout.decoded(data).keys == [.tab, .escape])
    }

    @Test func everyStandardKeyHasAStoredName() {
        for key in KeyBarKey.row {
            #expect(KeyBarKey(identifier: key.identifier) == key, "\(key.identifier)")
        }
    }

    @Test func addRemoveMoveAndCatalog() {
        var layout = KeyBarLayout(keys: [.escape, .tab, .returnKey])
        layout.add(.function(1))
        layout.add(.tab)
        layout.add(.composer)
        #expect(layout.keys == [.escape, .tab, .returnKey, .function(1)])
        layout.move(fromOffsets: IndexSet(integer: 3), toOffset: 0)
        #expect(layout.keys == [.function(1), .escape, .tab, .returnKey])
        layout.move(fromOffsets: IndexSet(integer: 0), toOffset: 4)
        #expect(layout.keys == [.escape, .tab, .returnKey, .function(1)])
        layout.remove(atOffsets: IndexSet([0, 2]))
        #expect(layout.keys == [.tab, .function(1)])
        #expect(!layout.available(.keys).contains(.tab))
        #expect(layout.available(.keys).contains(.escape))
        #expect(!layout.available(.function).contains(.function(1)))
    }

    @Test func savingAnEditedCustomKeyReplacesIt() {
        var custom = KeyBarCustomKey(title: "ls", kind: .text, value: "ls")
        var layout = KeyBarLayout(keys: [.custom(custom)])
        custom.value = "ls -la"
        layout.add(.custom(custom))
        #expect(layout.keys == [.custom(custom)])
    }

    @Test func strokesParseAsTheMacWritesShortcuts() throws {
        let strokes = try KeyBarStroke.parse("ctrl+b c").get()
        #expect(strokes.count == 2)
        #expect(strokes[0].mods == .control && strokes[0].usage == 0x05 && strokes[0].character == "b")
        #expect(strokes[1].mods.isEmpty && strokes[1].character == "c")
        let esc = try KeyBarStroke.parse("esc").get()[0]
        #expect(esc.usage == TerminalHIDUsage.escape && esc.character == nil)
        let f5 = try KeyBarStroke.parse("F5").get()[0]
        #expect(f5.usage == 0x3E)
        #expect(try KeyBarStroke.parse("f13").get()[0].usage == 0x68)
        let word = try KeyBarStroke.parse("alt+shift+left").get()[0]
        #expect(word.mods == [.alternate, .shift] && word.usage == TerminalHIDUsage.left)
        // An upper-case letter and a shifted symbol carry Shift.
        let upper = try KeyBarStroke.parse("A").get()[0]
        #expect(upper.mods == .shift && upper.usage == 0x04)
        let bang = try KeyBarStroke.parse("!").get()[0]
        #expect(bang.mods == .shift && bang.usage == 0x1E)
        #expect(try KeyBarStroke.parse("ctrl++").get()[0].mods.contains(.shift))
    }

    @Test func badStrokesSayWhy() {
        #expect(KeyBarStroke.parse("  ") == .failure(.empty))
        #expect(KeyBarStroke.parse("hyper+a") == .failure(.unknownModifier("hyper")))
        #expect(KeyBarStroke.parse("ctrl+banana") == .failure(.unknownKey("banana")))
        #expect(KeyBarStroke.parse("f99") == .failure(.unknownKey("f99")))
        #expect(KeyBarStroke.parse(Array(repeating: "a", count: 17).joined(separator: " ")) == .failure(.tooMany))
    }

    @Test func customKeyProblems() {
        #expect(KeyBarCustomKey(title: "", kind: .text, value: "x").problem == .noTitle)
        #expect(KeyBarCustomKey(title: "t", kind: .text, value: "").problem == .noText)
        #expect(KeyBarCustomKey(title: "t", kind: .text, value: "", pressesReturn: true).problem == nil)
        #expect(KeyBarCustomKey(title: "t", kind: .keys, value: "ctrl+nope").problem == .keys(.unknownKey("nope")))
        #expect(KeyBarCustomKey(title: "t", kind: .keys, value: "ctrl+a").problem == nil)
    }
}
