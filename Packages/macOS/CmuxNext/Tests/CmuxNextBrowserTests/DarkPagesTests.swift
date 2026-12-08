import AppKit
import CmuxNextBrowserCore
import Foundation
import JavaScriptCore
import Testing
@testable import CmuxNextBrowser

@Suite("DarkPages")
struct DarkPagesTests {
    @Test func policyRespectsAgentTabsSchemesOverridesAndKnownDarkSites() {
        let known = DarkPagesKnownSites.parse("""
        # Comment line
        github.com
        *.curseforge.com
        yts.*
        linear.app
        example.org/dark-only
        """)
        let lightURL = URL(string: "https://news.ycombinator.com/news")!
        let darkURL = URL(string: "https://docs.github.com/en")!
        let internalURL = URL(string: "cmux-page://cmux.settings/")!

        #expect(known.contains("github.com"))
        #expect(known.contains("docs.github.com"))
        #expect(known.contains("www.curseforge.com"))
        #expect(!known.contains("yts.mx"))
        #expect(!known.contains("news.ycombinator.com"))
        #expect(!known.contains("example.org"))

        // Agent-driven tabs are never darkened, even if the host has an explicit override.
        #expect(DarkPagesPolicy.decide(
            autoWhenDark: true, windowIsDark: true, url: lightURL,
            isAgentDriven: true, siteChoice: .on, knownDarkSites: known
        ) == .off)

        // Non-http(s) pages are never darkened.
        #expect(DarkPagesPolicy.decide(
            autoWhenDark: true, windowIsDark: true, url: internalURL,
            isAgentDriven: false, siteChoice: .on, knownDarkSites: known
        ) == .off)

        // Explicit per-site choices win over global mode and known-dark lists.
        #expect(DarkPagesPolicy.decide(
            autoWhenDark: false, windowIsDark: false, url: lightURL,
            isAgentDriven: false, siteChoice: .on, knownDarkSites: known
        ) == .on)
        #expect(DarkPagesPolicy.decide(
            autoWhenDark: true, windowIsDark: true, url: lightURL,
            isAgentDriven: false, siteChoice: .off, knownDarkSites: known
        ) == .off)

        // Automatic mode darkens unknown sites only in dark appearance and skips known dark sites.
        #expect(DarkPagesPolicy.decide(
            autoWhenDark: true, windowIsDark: true, url: lightURL,
            isAgentDriven: false, siteChoice: nil, knownDarkSites: known
        ) == .auto)
        #expect(DarkPagesPolicy.decide(
            autoWhenDark: true, windowIsDark: false, url: lightURL,
            isAgentDriven: false, siteChoice: nil, knownDarkSites: known
        ) == .off)
        #expect(DarkPagesPolicy.decide(
            autoWhenDark: true, windowIsDark: true, url: darkURL,
            isAgentDriven: false, siteChoice: nil, knownDarkSites: known
        ) == .own)
    }

    @Test @MainActor func storePersistsPerProfileAndKeepsIncognitoInMemory() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appending(path: "cmux-dark-pages-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let otr = OffTheRecordProfiles()
        let regular = BrowserProfileID(rawValue: UUID())
        let incognito = otr.begin()

        let store = DarkPagesStore(directory: tempDir, offTheRecord: otr)
        var notified: [(BrowserProfileID, String)] = []
        store.observe { profile, host in
            notified.append((profile, host))
            return true
        }

        store.set(.on, host: "News.YCombinator.com.", profile: regular)
        store.set(.on, host: "example.com", profile: incognito)
        await store.flush()

        #expect(store.choice(host: "news.ycombinator.com", profile: regular) == .on)
        #expect(store.choice(host: "example.com", profile: incognito) == .on)
        #expect(notified.count == 2)

        // Regular profile persisted to disk; incognito profile never wrote a file.
        let reloaded = DarkPagesStore(directory: tempDir, offTheRecord: otr)
        await reloaded.load(regular)
        await reloaded.load(incognito)
        #expect(reloaded.choice(host: "news.ycombinator.com", profile: regular) == .on)
        #expect(reloaded.choice(host: "example.com", profile: incognito) == nil)
    }

    @Test @MainActor func storeEditBeforeLoadPreservesExistingDiskHosts() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appending(path: "cmux-dark-pages-race-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let otr = OffTheRecordProfiles()
        let profile = BrowserProfileID(rawValue: UUID())

        let first = DarkPagesStore(directory: tempDir, offTheRecord: otr)
        first.set(.on, host: "existing.example", profile: profile)
        await first.flush()

        // Mutate a second host before the cold store finishes reading disk; both hosts must survive.
        let second = DarkPagesStore(directory: tempDir, offTheRecord: otr)
        second.set(.on, host: "new.example", profile: profile)
        await second.flush()

        let verify = DarkPagesStore(directory: tempDir, offTheRecord: otr)
        await verify.load(profile)
        #expect(verify.choice(host: "existing.example", profile: profile) == .on)
        #expect(verify.choice(host: "new.example", profile: profile) == .on)
    }

    @Test @MainActor func bundledResourcesAndRuntimeHandleCSPColor4AndLock() async throws {
        let store = DarkPagesStore(directory: nil, offTheRecord: OffTheRecordProfiles())
        await store.loadKnownSites()
        #expect(store.knownDarkSites.count > 100)
        #expect(store.isKnownDarkSite("github.com"))

        let script = await DarkPagesScript.applyScript(decision: .on)
        #expect(script.contains("__cmuxDarkEngine"))
        #expect(script.contains("__cmuxDarkPages"))

        let runtimeURL = try #require(Bundle.module.url(forResource: "BrowserDarkPagesRuntime", withExtension: "js"))
        let runtimeSource = try String(contentsOf: runtimeURL, encoding: .utf8)

        let context = try #require(JSContext())
        var jsException: String?
        context.exceptionHandler = { _, exception in jsException = exception?.toString() }
        _ = context.evaluateScript("""
        var enableCalls = 0;
        var insertedNodes = [];
        var appendedNodes = [];
        var globalMeta = null;
        var globalBg = "color(srgb 0.05 0.05 0.05)";
        var location = { protocol: "https:" };
        function Node() {}
        Node.prototype.insertBefore = function(child) { insertedNodes.push(child); return child; };
        Node.prototype.appendChild = function(child) { insertedNodes.push(child); return child; };
        function Element() {}
        Element.prototype = Object.create(Node.prototype);
        Element.prototype.append = function() {
            for (var i = 0; i < arguments.length; i++) appendedNodes.push(arguments[i]);
        };
        var head = new Element();
        var document = {
            contentType: "text/html",
            head: head,
            documentElement: new Element(),
            body: new Element(),
            querySelector: function(sel) {
                if (sel === 'meta[name="darkreader-lock"]') return globalMeta;
                return null;
            },
            querySelectorAll: function() { return []; }
        };
        function getComputedStyle() { return { backgroundColor: globalBg, colorScheme: "normal" }; }
        function makeProxyScript() {
            return {
                nodeName: "SCRIPT",
                classList: { contains: function(c) { return c === "darkreader--proxy"; } }
            };
        }
        var normalStyle = { nodeName: "STYLE", classList: { contains: function() { return false; } } };
        globalThis.__cmuxDarkEngine = function() {
            globalThis.DarkReader = {
                setFetchMethod: function() {},
                enable: function() {
                    enableCalls += 1;
                    document.head.insertBefore(makeProxyScript(), null);
                    document.head.append(makeProxyScript(), normalStyle);
                },
                disable: function() {}
            };
        };
        """)
        _ = context.evaluateScript(runtimeSource)
        #expect(jsException == nil)

        // CSS Color 4 dark background is detected as site's own dark theme in auto mode.
        #expect(context.evaluateScript("globalThis.__cmuxDarkPages.apply('auto', {brightness:100})")?.toString() == "own")

        // Explicit ON enables engine once, drops proxy <script> via insertBefore/append, keeps normal nodes, and avoids double enable.
        #expect(context.evaluateScript("globalThis.__cmuxDarkPages.apply('on', {brightness:100})")?.toString() == "on")
        #expect(context.evaluateScript("globalThis.__cmuxDarkPages.apply('on', {brightness:100})")?.toString() == "on")
        #expect(context.evaluateScript("enableCalls")?.toInt32() == 1)
        #expect(context.evaluateScript("insertedNodes.length")?.toInt32() == 0)
        #expect(context.evaluateScript("appendedNodes.length")?.toInt32() == 1)
        #expect(context.evaluateScript("appendedNodes[0].nodeName")?.toString() == "STYLE")

        // Page with `<meta name="darkreader-lock">` reports `own` even under explicit ON and on disable().
        _ = context.evaluateScript("globalMeta = {};")
        #expect(context.evaluateScript("globalThis.__cmuxDarkPages.apply('on', {brightness:100})")?.toString() == "own")
        #expect(context.evaluateScript("globalThis.__cmuxDarkPages.disable()")?.toString() == "own")
    }

    @Test @MainActor func followerAppliesFastPathHandlesLockAndSkipsProvisionalNav() async {
        let stores = BrowserSharedStores.inMemory()
        let engine = MockBrowserEngine(completesNavigationsImmediately: false)
        let tab = engine.makeMockTab(BrowserTabConfiguration())
        tab.pageInfoFake.darkPages = stores.darkPages
        tab.evaluationResult = .string("on")

        let siteA = URL(string: "https://site-a.example/")!
        let siteB = URL(string: "https://site-b.example/")!
        let navA = tab.makeNavigationID()
        tab.simulate(.started(navA, url: siteA))
        tab.simulate(.committed(navA, url: siteA))
        tab.simulate(.finished(navA))

        let follower = DarkPagesFollower()
        follower.follow(tab)

        // Turning ON site B while a provisional navigation to site B is in flight must NOT darken site A.
        stores.darkPages.set(.on, host: "site-b.example", profile: tab.profileID)
        await follower.waitForPendingApply()
        let navB = tab.makeNavigationID()
        tab.simulate(.started(navB, url: siteB))
        await follower.waitForPendingApply()
        #expect(evaluatedScripts(in: tab).isEmpty)

        // Once site B commits, Dark Reader runs; when site B finishes, the lightweight fast path runs.
        tab.simulate(.committed(navB, url: siteB))
        await follower.waitForPendingApply()
        let afterCommit = evaluatedScripts(in: tab)
        #expect(afterCommit.count == 1)
        #expect(afterCommit[0].contains("__cmuxDarkEngine"))

        tab.simulate(.finished(navB))
        await follower.waitForPendingApply()
        let afterFinish = evaluatedScripts(in: tab)
        #expect(afterFinish.count == 2)
        #expect(afterFinish[1].contains("__cmuxDarkPages.apply(\"on\""))
        #expect(!afterFinish[1].contains("__cmuxDarkEngine"))

        // Live agent takeover disables Dark Page immediately.
        tab.evaluationResult = .string("off")
        tab.markAgentDriven()
        await follower.waitForPendingApply()
        #expect(evaluatedScripts(in: tab).last?.contains("__cmuxDarkPages.disable()") == true)
        #expect(!stores.darkPages.isTabDarkened(tab.id))
    }

    @Test @MainActor func followerDisablesBackgroundTabAndPreservesStatusOnError() async {
        let stores = BrowserSharedStores.inMemory()
        let engine = MockBrowserEngine()
        let url = URL(string: "https://news.ycombinator.com/")!
        let tabA = engine.makeMockTab(BrowserTabConfiguration(initialURL: url))
        let tabB = engine.makeMockTab(BrowserTabConfiguration(initialURL: url))
        tabA.pageInfoFake.darkPages = stores.darkPages
        tabB.pageInfoFake.darkPages = stores.darkPages
        tabA.evaluationResult = .string("on")
        tabB.evaluationResult = .string("on")

        let follower = DarkPagesFollower()
        follower.follow(tabA)
        stores.darkPages.set(.on, host: "news.ycombinator.com", profile: tabA.profileID)
        await follower.waitForPendingApply()
        #expect(stores.darkPages.isTabDarkened(tabA.id))

        // Switch to tab B, turn Dark Page off, then switch back to tab A: tab A must run disable().
        follower.follow(tabB)
        await follower.waitForPendingApply()
        tabB.evaluationResult = .string("off")
        stores.darkPages.set(nil, host: "news.ycombinator.com", profile: tabB.profileID)
        await follower.waitForPendingApply()

        tabA.evaluationResult = .string("off")
        follower.follow(tabA)
        await follower.waitForPendingApply()
        #expect(evaluatedScripts(in: tabA).last?.contains("__cmuxDarkPages.disable()") == true)
        #expect(!stores.darkPages.isTabDarkened(tabA.id))

        // Closed-tab evaluate error must not poison the shared host status.
        stores.darkPages.recordStatus(.on, host: "news.ycombinator.com", profile: tabA.profileID)
        tabA.close()
        stores.darkPages.set(.on, host: "news.ycombinator.com", profile: tabA.profileID)
        await follower.waitForPendingApply()
        #expect(stores.darkPages.status(host: "news.ycombinator.com", profile: tabA.profileID) == .on)

        // Page reporting `<meta name="darkreader-lock">` (`own`) clears `.on` and preserves `.own`.
        let tabC = engine.makeMockTab(BrowserTabConfiguration(initialURL: URL(string: "https://locked.example/")!))
        tabC.pageInfoFake.darkPages = stores.darkPages
        tabC.evaluationResult = .string("own")
        follower.follow(tabC)
        stores.darkPages.set(.on, host: "locked.example", profile: tabC.profileID)
        await follower.waitForPendingApply()
        #expect(stores.darkPages.choice(host: "locked.example", profile: tabC.profileID) == nil)
        #expect(stores.darkPages.status(host: "locked.example", profile: tabC.profileID) == .own)
    }

    private func evaluatedScripts(in tab: MockBrowserTab) -> [String] {
        tab.commands.compactMap { command in
            if case .evaluate(let script) = command { return script }
            return nil
        }
    }
}
