import Testing
@testable import CmuxUpdater

/// The classic update prompt says what changes before it installs cmux NEXT (new tabs may open an agent,
/// Terminals in Settings, shortcuts and themes), and says nothing extra for classic's own updates.
@Suite struct NextEditionNoticeTests {
    @Test(arguments: ["2.0.0", "2.0.0-rc.1", "2.1.3", "1.0.0"])
    func classicOfferedNextExplainsTheChange(offered: String) throws {
        let notice = try #require(EditionPreference.nextEditionNotice(offered: offered, running: "0.65.2.2"))
        #expect(notice.contains("cmux NEXT"))
        #expect(notice.contains("Terminals"))
    }

    @Test(arguments: [("0.65.2.2", "0.65.3"), ("0.65.2", "0.66.0"), ("2.0.0", "3.0.0"), ("2.0.0", "2.0.1"),
                      ("0.65.2", "a1b2c3d"), ("0.65.2", ""), ("", "2.0.0")])
    func everyOtherUpdateSaysNothingExtra(running: String, offered: String) {
        #expect(EditionPreference.nextEditionNotice(offered: offered, running: running) == nil)
    }
}
