The current CmuxConversation catch-up jump can start while UIKit is still decelerating from a flick, so the animated target competes with stale momentum. The existing stop helper lived only in the legacy mobile kit and could not protect the current conversation package.

This change puts the stop operation in the shared CmuxMobileSupport package, keeps the existing `UIScrollView.haltScrollMomentum()` API as a forwarding wrapper, and stops momentum before the current conversation catch-up jump. Shared tests cover deceleration and the resting case.

Leo-ask: ask-9534dad51f ask-97460cdfcc
Leo-Ask-Trace: ask-9534dad51f,ask-97460cdfcc

What: Stop active iOS tracking and deceleration before the conversation catch-up jump moves to its unread target.
Why: The existing jump can compete with stale upward momentum, leaving the user short of the requested position.
Done when: A catch-up tap cancels the old momentum and reaches the target, with shared regression tests passing on the exact head.
Regression-of: manaflow-ai/cmux@5937c81ea879
Revalidated: 2d653572dd713e8f6fa182cc71753c040e3cc4fd:Packages/iOS/CmuxConversation/Sources/CmuxConversationUI/ConversationViewController+CatchUp.swift:140 (base path starts the animated offset without halting active momentum)

## Benefits / Drawbacks / Side effects / Past data

- Benefits: The iOS catch-up jump stops an active drag or deceleration before moving to the unread target, so the requested jump reaches its intended position.
- Drawbacks: The jump deliberately cancels any in-progress user scroll momentum at the moment the user taps the catch-up control.
- Side effects: The shared stop helper is used by the current conversation catch-up path and preserves the existing mobile-kit forwarding API. It changes no layout, persistence, networking, or copy.
- Past data: No stored data is read or rewritten. Existing conversations and scroll state remain compatible.

## How to try it

On iOS, open a conversation with unread messages, flick the transcript so it is still moving, then tap the catch-up arrow. The transcript should stop the old momentum and move to the first unread row.

## Clause coverage

- Addressed: the iOS jump-to-bottom/catch-up action cancels active tracking and deceleration before setting its target offset.
- Addressed: current conversation code can use the shared helper without depending on the legacy mobile-kit implementation.
- Addressed: the existing mobile-kit `haltScrollMomentum()` API remains available and forwards to the shared implementation.
- Addressed: focused tests cover a decelerating scroll view and a resting scroll view.
- Outside this change: screen-sharing and connectivity routing, terminal projection design, long-chat loading, and streaming throughput were not changed or claimed here.

## Testing

- `cmux-ci run --step ios-kit --ref c0fbf09058a68745218a7d4ea6231425378eb397`: the measured CmuxMobileKit test phase passed 35 tests. The wrapper then exited 1 after a `CmuxMobileKit` child process outlived the step and emitted no further output.
- `cmux ios verify --pr 78841` at `c0fbf09058a68745218a7d4ea6231425378eb397`: simulator builds began successfully, then both simulator legs were cancelled when the `ios-kit` step failed. No simulator test verdict was produced.
- The added UIKit tests require an Apple platform and were exercised through the fleet kit step above.

## Proof

No capture: this changes scroll behavior before a programmatic jump and does not change layout or pixels.

The exact head reviewed here is `c0fbf09058a68745218a7d4ea6231425378eb397`. The four changed files are the shared helper, its tests, the current conversation catch-up call site, and the mobile-kit forwarding wrapper.

## Checklist

- [x] Behavior change has focused regression tests.
- [x] Existing public scrolling API is preserved through a forwarding wrapper.
- [x] Exact-head source diff was reviewed by a subagent.
- [x] No localization, data migration, backend, or user-facing copy change is involved.
- [ ] Full simulator verification is still pending because the fleet `ios-kit` wrapper failed after its measured tests completed.

## Changelog

Fixed: Tapping the iOS conversation catch-up jump stops active scroll momentum before moving to the target.



🤖 Generated with [Codex](https://openai.com/codex)

Agent session: [agent session](https://cmux.com/deeplink/agent?id=aid-ef52dfaf01e27132699a&model=gpt-6.2-sol)
