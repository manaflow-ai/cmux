// The chat front's first interaction at launch: the frame where the composer first drew a key the person typed.
// Once per document, and only while a launch harness reads the marks (the host's `__snapshot/chat.js` sets
// `__cmuxLaunchMeasured`, as for launchSettle.ts): the page reports `pane.inputEchoed {echoedEpochMs}` and the host
// turns it into the launch mark `agent_pane.input_echoed` on the process's clock (AgentPaneLaunchTimings
// `inputEchoed`), the stage `first_interaction` of a chat front (scripts/ci/launch_tti_check.py). A person's launch
// runs nothing here.
//
// A key the chat's saved copy swallowed (chatSnapshot/live.ts) never reaches this watch; a change of the prompt
// with no typed key before it (a restored draft) is no echo.
//
// A key typed before the page took keys never fires a keydown here: the host's key router queues it and inserts it
// with `execCommand('insertText')` once the composer has focus (PageInputReadiness `insertTypedAhead`, which
// dispatches TYPED_AHEAD_EVENT first). That insert is the person's key too, so it counts as one; without it the
// launch probe's key, typed at the live chat's first paint, never read an echo (6 of 6 chat rounds, job 141017485635).

/// The event the host's typed-ahead insert dispatches on the window right before it inserts (PageInputReadiness.Edit).
export const TYPED_AHEAD_EVENT = "cmux:typed-ahead";

type Report = (method: string, params: Record<string, unknown>) => Promise<unknown>;

const CAPTURE_PASSIVE: AddEventListenerOptions = { capture: true, passive: true };
const SWALLOW = () => undefined;

let report: Report | undefined;
let keyed = false;
let reported = false;

/// Starts this document's watch for the person's first key (call it at the chat's first paint); later calls, and
/// every call with no launch harness reading, do nothing. `send` posts the report once.
export function watchLaunchInputEcho(send: Report, doc: Document = document): void {
  const view = doc.defaultView;
  const measured = (view as (Window & { __cmuxLaunchMeasured?: boolean }) | null)?.__cmuxLaunchMeasured === true;
  if (report || reported || !view || !measured) return;
  report = send;
  const key = () => {
    keyed = true;
    view.removeEventListener("keydown", key, true);
    view.removeEventListener(TYPED_AHEAD_EVENT, key, true);
  };
  view.addEventListener("keydown", key, CAPTURE_PASSIVE);
  view.addEventListener(TYPED_AHEAD_EVENT, key, CAPTURE_PASSIVE);
}

/// The composer's prompt changed (ComposerBox `onChange`): the first change after a typed key reports the frame
/// that draws it, once.
export function composerChanged(view: Window = window): void {
  if (reported || !report || !keyed) return;
  reported = true;
  const send = report;
  // After the frame that draws the change (the paint report's own rAF + task, App.tsx `pane.painted`).
  view.requestAnimationFrame(() =>
    view.setTimeout(() => void send("pane.inputEchoed", { echoedEpochMs: Date.now() }).catch(SWALLOW), 0),
  );
}

/// Tests only: a fresh document's state.
export function resetLaunchInputEchoForTest(): void {
  report = undefined;
  keyed = false;
  reported = false;
}
