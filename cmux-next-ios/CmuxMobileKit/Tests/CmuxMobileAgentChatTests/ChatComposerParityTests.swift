@testable import CmuxMobileAgentChat
import CmuxMobileModel
import Testing

/// The chat composer drawn as the Workspaces list's inline composer (Aziz, 2026-12-15: "the effort
/// is its own picker, the folder picker which only exists if the session isnt launched", and the
/// file previews "with the nice pdf labels").
struct ChatComposerParityTests {
    private static let effort = ACPConfigOption(
        id: "effort", name: "Effort", category: "thought_level", currentValue: "high",
        options: [.init(value: "low", name: "Low"), .init(value: "medium", name: "Medium"), .init(value: "high", name: "High")])

    private static let claude = AgentHarnessChoice(
        id: "claude", name: "Claude Code", family: "claude",
        models: [AgentModelChoice(id: "opus", name: "Opus 5.5", efforts: ["low", "medium", "high"], defaultEffort: "medium")],
        defaultModel: "opus", startEffort: "low")

    // MARK: Effort, its own chip

    @Test func theEffortChipListsTheAgentsLevelsWithTheOneInForce() throws {
        let menu = try #require(ChatEffortMenu(option: Self.effort, harness: nil, model: nil))
        #expect(menu.optionID == "effort")
        #expect(menu.levels.map(\.value) == ["low", "medium", "high"])
        #expect(menu.current == "high")
        #expect(menu.title == "High")
    }

    @Test func theModelsOwnLevelIsMarkedDefaultWhenTheMacsCatalogNamesIt() throws {
        let menu = try #require(ChatEffortMenu(option: Self.effort, harness: Self.claude, model: "opus"))
        #expect(menu.levels.filter(\.isDefault).map(\.value) == ["medium"])
    }

    @Test func withoutTheCatalogNoLevelIsMarkedDefault() throws {
        // ACP's own effort option carries no default: none is guessed.
        let menu = try #require(ChatEffortMenu(option: Self.effort, harness: nil, model: "opus"))
        #expect(menu.levels.allSatisfy { !$0.isDefault })
    }

    @Test func anAgentWithNoLevelsHasNoEffortChip() {
        #expect(ChatEffortMenu(option: nil, harness: Self.claude, model: "opus") == nil)
        #expect(ChatEffortMenu(option: ACPConfigOption(id: "effort", category: "thought_level", options: []), harness: nil, model: nil) == nil)
    }

    @Test func aLevelWithNoNameIsNamedForItsValue() throws {
        let option = ACPConfigOption(id: "effort", category: "thought_level", currentValue: "xhigh", options: [.init(value: "xhigh")])
        let menu = try #require(ChatEffortMenu(option: option, harness: nil, model: nil))
        #expect(menu.title == AgentSettingChoice.name(for: "xhigh"))
    }

    // MARK: Folder chip

    @Test func theFolderMenuListsTheCurrentFolderFirstThenTheRecentsOnce() {
        let menu = ChatFolderMenu(current: "/Users/me/app", recent: ["/Users/me/web", "/Users/me/app", " ", "/Users/me/web"])
        #expect(menu.folders == ["/Users/me/web", "/Users/me/app"])
        let fresh = ChatFolderMenu(current: "/Users/me/new", recent: ["/Users/me/web"])
        #expect(fresh.folders == ["/Users/me/new", "/Users/me/web"])
    }

    @Test func aFolderIsNamedByItsLastPart() {
        #expect(ChatFolderMenu.name("/Users/me/cmux") == "cmux")
        #expect(ChatFolderMenu.name("~/Projects/site") == "site")
        #expect(ChatFolderMenu.name("~") == "Home")
        #expect(ChatFolderMenu.name("") == nil)
    }
}

#if os(iOS)
/// The file chip's kind (the inline composer's, now shared): each family by extension, its label.
struct ComposerFileKindTests {
    @Test(arguments: [
        ("report.pdf", ComposerFileKind.Family.pdf, "PDF"),
        ("REPORT.PDF", .pdf, "PDF"),
        ("clip.mov", .video, "MOV"),
        ("clip.mp4", .video, "MP4"),
        ("shot.png", .image, "PNG"),
        ("photo.jpeg", .image, "JPEG"),
        ("data.csv", .sheet, "CSV"),
        ("book.xlsx", .sheet, "XLSX"),
        ("bundle.zip", .archive, "ZIP"),
        ("main.swift", .code, "SWIF"),
        ("lib.rs", .code, "RS"),
        ("config.json", .code, "JSON"),
        ("README.md", .text, "MD"),
        ("notes.txt", .text, "TXT"),
        ("blob.bin", .other, "BIN"),
        ("Makefile", .other, "FILE"),
    ])
    func kind(name: String, family: ComposerFileKind.Family, label: String) {
        let kind = ComposerFileKind(name: name)
        #expect(kind.family == family)
        #expect(kind.label == label)
    }

    @Test func eachFamilyHasItsOwnGlyph() {
        let families: [ComposerFileKind.Family] = [.pdf, .video, .image, .sheet, .archive, .code, .text, .other]
        let names = ["a.pdf", "a.mov", "a.png", "a.csv", "a.zip", "a.swift", "a.md", "a.bin"]
        let symbols = names.map { ComposerFileKind(name: $0).symbol }
        #expect(Set(symbols).count == families.count)
        #expect(ComposerFileKind(name: "a.pdf").symbol == "doc.richtext.fill")
    }

    @Test func theCaptionIsTheKindAndSize() {
        let pdf = ComposerFileKind(name: "spec.pdf")
        #expect(ComposerFileKind.caption(kind: pdf, byteCount: nil) == "PDF")
        #expect(ComposerFileKind.caption(kind: pdf, byteCount: 2048).hasPrefix("PDF · "))
    }
}
#endif
