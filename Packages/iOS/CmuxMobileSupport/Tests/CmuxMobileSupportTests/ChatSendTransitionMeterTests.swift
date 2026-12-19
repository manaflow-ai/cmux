import CoreGraphics
import Foundation
import Testing
@testable import CmuxMobileSupport

/// `ChatSendTransitionMeter`: the frames a real Mac and an iPhone with Reduce Motion on showed for a
/// send (2026-12-12) break each rule; the frames of a send as it should be drawn break none.
struct ChatSendTransitionMeterTests {
    private static let composer = CGRect(x: 24, y: 774, width: 354, height: 46)
    private static let insideButton = CGRect(x: 338, y: 781, width: 32, height: 32)
    private static let outsideButton = CGRect(x: 356, y: 806, width: 32, height: 32)

    private static func frame(_ index: Int, message: Bool = true, working: Bool = false, older: Bool = true,
                              button: CGRect? = insideButton, olderY: CGFloat? = nil, sentY: CGFloat? = nil,
                              keyboard: CGFloat = 874) -> ChatSendTransitionMeter.Frame {
        ChatSendTransitionMeter.Frame(time: Double(index) / 60, messageShown: message, workingShown: working, olderShown: older,
                                      sendButton: button, composer: composer, olderRowY: olderY, sentMessageY: sentY, keyboardTop: keyboard)
    }

    /// The send's scroll: a critically damped spring of `ChatSendMotion.scrollResponse`.
    private static func spring(_ time: Double) -> Double {
        let omega = 2 * Double.pi / ChatSendMotion.scrollResponse
        return 1 - (1 + omega * time) * exp(-omega * time)
    }

    @Test func aSendAsItShouldBeDrawnBreaksNoRule() {
        var meter = ChatSendTransitionMeter()
        meter.begin(hadTurns: true)
        for index in 0..<60 {
            let time = Double(index) / 60
            // The keyboard's 328 pt over 0.38 s, the older turns 600 pt up on the send's spring,
            // "Working" from the fourth frame, under the message.
            let keyboard = 546 + 328 * min(1, time / 0.38)
            meter.add(Self.frame(index, working: index >= 3, olderY: 400 - 600 * Self.spring(time), keyboard: keyboard))
        }
        #expect(meter.sends == 1)
        #expect(meter.frames == 60)
        #expect(meter.workingFirst == 0)
        #expect(meter.blank == 0)
        #expect(meter.buttonOutside == 0)
        #expect(meter.buttonAway == 0)
        #expect(meter.olderJumps == 0)
        #expect(meter.sentJumps == 0)
        #expect(meter.keyboardDrops == 0)
        #expect(meter.buttonFrames == 60)
        #expect(meter.keyboardMoves >= 20)
        #expect(meter.summary.hasSuffix("stlog=-"))
    }

    /// The frames of 2026-12-12: the keyboard gone and the older turns 210 pt lower in the first
    /// frame, then only "Working", then the message fading in; the button under the composer's corner.
    @Test func theSendARealPhoneShowedBreaksEveryRule() {
        var meter = ChatSendTransitionMeter()
        meter.begin(hadTurns: true)
        meter.add(Self.frame(0, message: false, olderY: 300, keyboard: 546))
        meter.add(Self.frame(1, message: false, button: Self.outsideButton, olderY: 510, keyboard: 874))
        meter.add(Self.frame(2, message: false, button: Self.outsideButton, olderY: 510))
        meter.add(Self.frame(3, message: false, working: true, older: false, button: Self.outsideButton))
        meter.add(Self.frame(4, message: false, working: true, older: false, button: Self.outsideButton))
        for index in 5..<30 { meter.add(Self.frame(index, working: true, older: false, button: index < 20 ? Self.outsideButton : Self.insideButton)) }
        #expect(meter.workingFirst == 2)
        #expect(meter.blank == 2)
        #expect(meter.buttonOutside == 19)
        #expect(meter.olderJumps == 1)
        #expect(meter.keyboardDrops == 1)
        #expect(meter.keyboardMoves == 1)
        #expect(meter.summary.contains("stw=2 ste=2 stb=19 stba=0 stbf=30 stj=1 stk=1 stkm=1"))
    }

    /// Reduce Motion off, 2026-12-12: the stop circle at the composer's leading edge, inside the
    /// card, moving to the trailing end over twelve frames.
    @Test func aButtonThatCrossesTheComposerIsAwayFromItsEnd() {
        var meter = ChatSendTransitionMeter()
        meter.begin(hadTurns: true)
        for index in 0..<30 {
            let x = min(338, 30 + CGFloat(index) * 26)
            meter.add(Self.frame(index, button: CGRect(x: x, y: 781, width: 32, height: 32)))
        }
        #expect(meter.buttonOutside == 0)
        #expect(meter.buttonAway == 12)
        #expect(meter.summary.contains("stba=12"))
    }

    @Test func anEmptyChatsFirstMessageHasNothingToGoBlank() {
        var meter = ChatSendTransitionMeter()
        meter.begin(hadTurns: false)
        meter.add(Self.frame(0, message: false, older: false))
        #expect(meter.blank == 0)
    }

    /// A read after a stalled main thread spans several frames: the spring's move over them is no jump,
    /// and a keyboard that moved for that long did not drop.
    @Test func aLateReadIsJudgedOverTheTimeItSpans() {
        var meter = ChatSendTransitionMeter()
        meter.begin(hadTurns: true)
        meter.add(Self.frame(0, olderY: 400, keyboard: 546))
        // 140 ms later (the frames the chat takes its new turn in).
        let late = ChatSendTransitionMeter.Frame(time: 0.14, messageShown: true, workingShown: false, olderShown: true,
                                                 sendButton: nil, composer: Self.composer,
                                                 olderRowY: 400 - 600 * Self.spring(0.14), keyboardTop: 546 + 328 * 0.14 / 0.38)
        meter.add(late)
        for index in 9..<60 {
            let time = Double(index) / 60
            meter.add(Self.frame(index, olderY: 400 - 600 * Self.spring(time), keyboard: 546 + 328 * min(1, time / 0.38)))
        }
        #expect(meter.olderJumps == 0)
        #expect(meter.keyboardDrops == 0)
    }

    @Test func jumpsCountOverEverySend() {
        var meter = ChatSendTransitionMeter()
        for _ in 0..<2 {
            meter.begin(hadTurns: true)
            meter.add(Self.frame(0, olderY: 300))
            meter.add(Self.frame(1, olderY: 510))
        }
        #expect(meter.sends == 2)
        #expect(meter.olderJumps == 2)
    }

    @Test func aSentBubbleInsetHandoffIsCountedAsAJump() {
        var meter = ChatSendTransitionMeter()
        meter.begin(hadTurns: true)
        meter.add(Self.frame(0, sentY: 420))
        meter.add(Self.frame(1, sentY: 414))
        // The recording's keyboard/inset race moved the real row by roughly a bubble in one
        // display frame after the flight copy had landed.
        meter.add(Self.frame(2, sentY: 470))
        #expect(meter.sentJumps == 1)
        #expect(meter.summary.contains("stsj=1"))
    }

    @Test func aFastInitialFlightFrameIsNotAJumpBeforeTheBubbleRises() {
        var meter = ChatSendTransitionMeter()
        meter.begin(hadTurns: true)
        meter.add(Self.frame(0, sentY: 760))
        meter.add(Self.frame(1, sentY: 690))
        meter.add(Self.frame(2, sentY: 650))
        #expect(meter.sentJumps == 0)
    }

    @Test func framesPastTheWindowAreNotJudged() {
        var meter = ChatSendTransitionMeter()
        meter.begin(hadTurns: true)
        meter.add(ChatSendTransitionMeter.Frame(time: 1.2, messageShown: false, workingShown: true, olderShown: false,
                                                sendButton: Self.outsideButton, composer: Self.composer, olderRowY: nil, keyboardTop: 874))
        #expect(meter.frames == 0)
        #expect(meter.workingFirst == 0)
    }
}
