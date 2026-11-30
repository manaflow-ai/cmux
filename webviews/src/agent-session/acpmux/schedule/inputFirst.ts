// A transcript snapshot scheduler where the frame a key landed in draws the key first: the snapshot
// waits one frame, never two in a row, so a streaming reply's growth doesn't paint in the typed
// key's frame (composer typing bench L1, WebKit). Used by the pane (mountModel.tsx) and the guest
// page (guest/GuestTranscript.tsx), both of which put a composer beside a streaming transcript.
// Leo: "improve performance (chat, everything related)".

/// A key this recent (ms) at the frame's start, about one 60 Hz frame, makes that frame the key's.
/// CI arms (L1 WebKit paint p95): 8 ms 23-28, 12 ms 24-27, 17 ms 22-25, none 25-28.
export const KEY_FRAME_MS = 17;

type Frame = (run: () => void) => () => void;

/** `scheduleFrame` for AcpmuxDirectClient: one snapshot per frame, behind a key's frame. */
export function inputFirstFrames(
  doc: Pick<Document, "addEventListener">,
  nextFrame: Frame,
  now: () => number = () => performance.now(),
): Frame {
  let keyAt = -Infinity;
  let yielded = false;
  doc.addEventListener("keydown", () => void (keyAt = now()), { capture: true, passive: true });
  return (run) => {
    let cancel = nextFrame(() => {
      if (yielded || now() - keyAt >= KEY_FRAME_MS) {
        yielded = false;
        return run();
      }
      yielded = true;
      cancel = nextFrame(() => {
        yielded = false;
        run();
      });
    });
    return () => cancel();
  };
}
