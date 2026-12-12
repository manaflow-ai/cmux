@testable import CmuxNextBrowser
import Testing

/// The page capture worker's lines are read off the main actor (CEFPageCaptureWorkerLine, on CEFPageCaptureLines'
/// queue): `scripts/cmux-next/check-main-actor-work.py` failed feat-cmux-next on the JSON decode cmux#72991 put in
/// the main-actor CEFPageCapture.workerSaid. The read line keeps every field the main actor acted on, and a line of
/// a sink a later prepare replaced is dropped there, as the shim drops its own old generation.
@MainActor struct CEFPageCaptureWorkerLineTests {
    @Test func eachKindIsReadWithTheFieldsItsHandlerUses() {
        #expect(CEFPageCaptureWorkerLine(json: #"{"ready":{}}"#) == .ready)
        #expect(CEFPageCaptureWorkerLine(json: #"{"gone":{}}"#) == .gone)
        #expect(CEFPageCaptureWorkerLine(json: #"{"permissions":{"screen_recording":false}}"#) == .permissions(screenRecording: false))
        #expect(CEFPageCaptureWorkerLine(json: #"{"permissions":{}}"#) == .permissions(screenRecording: nil))
        #expect(CEFPageCaptureWorkerLine(json: #"{"error":{"code":"needs_grant","of":"sources","id":7}}"#)
            == .error(code: "needs_grant", of: "sources", id: 7, namesRequest: true))
        #expect(CEFPageCaptureWorkerLine(json: #"{"error":{"code":"capture_failed"}}"#)
            == .error(code: "capture_failed", of: nil, id: nil, namesRequest: false))
        #expect(CEFPageCaptureWorkerLine(json: #"{"location":{"status":3,"services":false}}"#) == .location(status: 3, services: false))
        #expect(CEFPageCaptureWorkerLine(json: #"{"location":{}}"#) == .location(status: 0, services: true))
        #expect(CEFPageCaptureWorkerLine(json: #"{"location_refused":{"id":2,"browser":9}}"#) == .locationRefused(namesRequest: true, browser: 9))
        #expect(CEFPageCaptureWorkerLine(json: #"{"location_refused":{}}"#) == .locationRefused(namesRequest: false, browser: nil))
        #expect(CEFPageCaptureWorkerLine(json: #"{"started":{"id":1}}"#) == .other("started"))
    }

    @Test func aSourcesAnswerListsTheMainDisplayFirstThenWindowsWithTitles() {
        let json = #"""
        {"sources":{"id":4,"displays":[{"id":"d2","width":10,"height":20},{"id":"d1","width":30,"height":40,"main":true}],
         "windows":[{"id":"w1","title":"Notes","width":5,"height":6},{"id":"w2","title":""}]}}
        """#
        guard case .sources(let id, let sources) = CEFPageCaptureWorkerLine(json: json) else {
            Issue.record("not a sources line")
            return
        }
        #expect(id == 4)
        #expect(sources.map(\.id) == ["d1", "d2", "w1"])
        #expect(sources.first?.isMain == true)
    }

    @Test func aLineThatIsNotOneObjectOfOneKindIsNotRead() {
        #expect(CEFPageCaptureWorkerLine(json: "not json") == nil)
        #expect(CEFPageCaptureWorkerLine(json: #"{"ready":{},"gone":{}}"#) == nil)
        #expect(CEFPageCaptureWorkerLine(json: #"{"ready":1}"#) == nil)
    }

    @Test func aLineOfAReplacedSinkIsDropped() {
        let capture = CEFPageCapture(helper: nil)
        capture.workerSaid(.permissions(screenRecording: false), sink: 1)
        #expect(!capture.workerSawGrantOff, "a line of a sink the shim no longer holds reached the capture")
        capture.workerSaid(.permissions(screenRecording: false), sink: 0)
        #expect(capture.workerSawGrantOff, "a line of the current sink was dropped")
    }
}
