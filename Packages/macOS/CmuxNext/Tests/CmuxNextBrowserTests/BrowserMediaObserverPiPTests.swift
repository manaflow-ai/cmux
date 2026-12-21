@testable import CmuxNextBrowser
import CmuxNextBrowserCore
import Foundation
import JavaScriptCore
import Testing

/// Picture in Picture capability gating and playback observer resync in JavaScriptCore:
/// audio-only `<video>` streams (such as YouTube Music Song mode, `videoWidth == 0`) report
/// `canPip: false` and never invoke a dead `requestPictureInPicture()`; real videos with PiP
/// support report `canPip: true` and enter/exit cleanly; buffering resyncs position on `playing`.
@Suite struct BrowserMediaObserverPiPTests {
    static let page = """
    var intervals = new Map(), timeouts = [], nextTimer = 1, posted = [], listeners = {}, ready = true;
    function setInterval(f) { var id = nextTimer++; intervals.set(id, f); return id; }
    function clearInterval(id) { intervals.delete(id); }
    function setTimeout(f) { timeouts.push(f); return nextTimer++; }
    function runTimeouts() { for (var i = 0; i < 20 && timeouts.length; i++) { var t = timeouts; timeouts = []; t.forEach(function (f) { f(); }); } }
    function addEventListener(type, f) { (listeners[type] = listeners[type] || []).push(f); }
    function fire(type, target) { (listeners[type] || []).forEach(function (f) { f({ type: type, target: target }); }); runTimeouts(); }
    var window = this, top = this, frames = { length: 0 }, navigator = {}, location = { href: 'https://music.youtube.com/' };
    var media = [];
    var pipRequests = 0, pipExits = 0;
    function CustomEvent(type, init) { this.type = type; this.detail = init ? init.detail : null; }
    var document = {
      title: 'day by day',
      pictureInPictureEnabled: true,
      pictureInPictureElement: null,
      visibilityState: 'visible',
      addEventListener: function () {},
      dispatchEvent: function () { return true; },
      exitPictureInPicture: function () { pipExits += 1; document.pictureInPictureElement = null; return Promise.resolve(); },
      querySelectorAll: function (s) {
        if (s === 'video') return media.filter(function (m) { return m.tagName === 'VIDEO'; });
        return /video|audio/.test(s) ? media : [];
      },
    };
    function makeVideo(opts) {
      opts = opts || {};
      var v = {
        tagName: 'VIDEO',
        paused: opts.playing === false,
        ended: false,
        currentTime: opts.currentTime || 12,
        duration: opts.duration || 180,
        muted: false,
        volume: 1,
        playbackRate: 1,
        isConnected: true,
        readyState: opts.readyState !== undefined ? opts.readyState : 4,
        clientWidth: opts.videoWidth !== undefined ? opts.videoWidth : 640,
        clientHeight: opts.videoHeight !== undefined ? opts.videoHeight : 360,
        videoWidth: opts.videoWidth !== undefined ? opts.videoWidth : 640,
        videoHeight: opts.videoHeight !== undefined ? opts.videoHeight : 360,
        disablePictureInPicture: !!opts.disablePictureInPicture,
        ownerDocument: document,
        requestPictureInPicture: function () {
          pipRequests += 1;
          document.pictureInPictureElement = v;
          return Promise.resolve();
        },
      };
      return v;
    }
    function lastReport() { return JSON.parse(posted[posted.length - 1]).report; }
    """

    static func context() throws -> JSContext {
        let context = try #require(JSContext())
        context.exceptionHandler = { _, exception in Issue.record("page script threw: \(exception?.toString() ?? "?")") }
        context.evaluateScript(page)
        context.evaluateScript(BrowserMediaState.observerScript(post: "posted.push(JSON.stringify(message))", ready: "ready"))
        context.evaluateScript("runTimeouts()")
        return context
    }

    @Test func audioOnlyVideoTagReportsNoVideoAndNoPiP() throws {
        let context = try Self.context()
        context.evaluateScript("var v = makeVideo({ videoWidth: 0, videoHeight: 0 }); media = [v]; fire('play', v);")
        #expect(context.evaluateScript("lastReport().video").toBool() == false)
        #expect(context.evaluateScript("lastReport().canPip").toBool() == false)
        let pipResult = context.evaluateScript(BrowserMediaCommand.pictureInPictureScript)?.toString()
        #expect(pipResult == "noVideo", "audio-only <video> should not attempt PiP, got \(String(describing: pipResult))")
        #expect(context.evaluateScript("pipRequests").toInt32() == 0)
    }

    @Test func disablePictureInPictureReportsVideoButNotCanPip() throws {
        let context = try Self.context()
        context.evaluateScript("var v = makeVideo({ disablePictureInPicture: true }); media = [v]; fire('play', v);")
        #expect(context.evaluateScript("lastReport().video").toBool() == true)
        #expect(context.evaluateScript("lastReport().canPip").toBool() == false)
        let pipResult = context.evaluateScript(BrowserMediaCommand.pictureInPictureScript)?.toString()
        #expect(pipResult == "unsupported")
        #expect(context.evaluateScript("pipRequests").toInt32() == 0)
    }

    @Test func realVideoReportsCanPipAndTogglesEnterExit() throws {
        let context = try Self.context()
        context.evaluateScript("var v = makeVideo({ videoWidth: 1280, videoHeight: 720 }); media = [v]; fire('play', v);")
        #expect(context.evaluateScript("lastReport().video").toBool() == true)
        #expect(context.evaluateScript("lastReport().canPip").toBool() == true)

        let entered = context.evaluateScript(BrowserMediaCommand.pictureInPictureScript)?.toString()
        #expect(entered == "entered")
        #expect(context.evaluateScript("pipRequests").toInt32() == 1)

        let exited = context.evaluateScript(BrowserMediaCommand.pictureInPictureScript)?.toString()
        #expect(exited == "exited")
        #expect(context.evaluateScript("pipExits").toInt32() == 1)
    }

    @Test func switchingFromAudioOnlyToVideoTrackUpdatesCanPipOnResize() throws {
        let context = try Self.context()
        context.evaluateScript("var v = makeVideo({ videoWidth: 0, videoHeight: 0 }); media = [v]; fire('play', v);")
        #expect(context.evaluateScript("lastReport().canPip").toBool() == false)
        context.evaluateScript("v.videoWidth = 1280; v.videoHeight = 720; fire('resize', v);")
        #expect(context.evaluateScript("lastReport().video").toBool() == true)
        #expect(context.evaluateScript("lastReport().canPip").toBool() == true)
    }

    @Test func resumingAfterBufferingStallResyncsPositionImmediately() throws {
        let context = try Self.context()
        context.evaluateScript("var v = makeVideo({ currentTime: 20 }); media = [v]; fire('play', v);")
        let countBefore = context.evaluateScript("posted.length").toInt32()
        context.evaluateScript("fire('waiting', v); v.currentTime = 20; fire('playing', v);")
        #expect(context.evaluateScript("posted.length").toInt32() > countBefore, "resuming after buffering did not resync position")
    }

    @Test func browserMediaStateReportParsesCanPipAndFloatingAlwaysAllowsExit() throws {
        let audioOnlyVideo = try #require(BrowserMediaState.report(["title": "Song", "playing": true, "video": false, "canPip": false]) ?? nil)
        #expect(!audioOnlyVideo.canPictureInPicture)
        let disabledPip = try #require(BrowserMediaState.report(["title": "Clip", "playing": true, "video": true, "canPip": false]) ?? nil)
        #expect(disabledPip.isVideo && !disabledPip.canPictureInPicture)
        let floating = try #require(BrowserMediaState.report(["title": "Clip", "playing": true, "video": true, "canPip": false, "pip": true]) ?? nil)
        #expect(floating.isPictureInPicture && floating.canPictureInPicture)
    }
}
