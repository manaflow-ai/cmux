import CmuxNextBrowserTabs
import Testing

/// Leo 2026-12-10: "randomly, a white new tab in our built in browwser sometimes opens ... idk why". Every browser
/// tab open logs its caller and the run that asked, so a blank tab is traced to its path; a URL's path never shows.
struct BrowserTabOpenLogTests {
    @Test func aBlankOpenOutsideARunNamesItsCaller() {
        for blank in ["", "about:blank", "chrome://newtab/"] {
            let line = BrowserTabOpenLog.line(url: blank, activate: false, profile: "default", run: nil,
                                              caller: "CmuxNextApp/BrowserHost/AppBrowserHostTabs.swift:233")
            #expect(line == "browser tab open caller=CmuxNextApp/BrowserHost/AppBrowserHostTabs.swift:233 origin=none "
                + "view=no-run url=blank activate=false profile=default")
        }
    }

    @Test func aScriptedOpenNamesItsOriginAndKeepsOnlyTheHost() {
        let line = BrowserTabOpenLog.line(url: "https://github.com/manaflow-ai/cmux/pull/1?token=x", activate: true,
                                          profile: nil, run: ("cli", false), caller: "PaneBrowserTabOpener.swift:136")
        #expect(line.contains("origin=cli view=refused url=https://github.com activate=true profile=-"))
        #expect(!line.contains("pull"))
        #expect(!line.contains("token"))
    }
}
