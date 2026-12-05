// l10n-allow-file: test fixture error text, not shipped UI.
// acpmux in a macOS login that ended (a log out or a WindowServer crash) fails each turn typed
// `daemon.login_session_ended`. Its card says to reopen cmux and offers no Sign in, Retry or Switch
// model: each would fail the same way until acpmux starts in the login the person is in now.
import { expect, test } from "bun:test";
import { renderToStaticMarkup } from "react-dom/server";
import { AcpmuxDirectClient, type EventRecord } from "../direct";
import type { AcpmuxSnapshot } from "../model";
import { errorRecovery } from "./errorRecovery";
import { TurnActionsContext, type TurnActions } from "./turnActions";
import { TurnFooter } from "./TurnRows";
import { turnView } from "./turns";

const SESSION = "login-ended";
const TEXT =
  "acpmux runs in a macOS login that ended (a log out or a WindowServer crash), so this agent cannot read your keychain or your preferences. Quit and reopen cmux, or run `acpmux daemon shutdown` in a terminal and send your message again: acpmux then starts in the login you are in now. Your chats are kept.";

function replay(events: EventRecord[]): AcpmuxSnapshot {
  let snapshot: AcpmuxSnapshot | undefined;
  const client = AcpmuxDirectClient.replay(SESSION, events, (next) => (snapshot = next));
  try {
    client.seekReplay(events.at(-1)!.seq);
  } finally {
    client.close();
  }
  return snapshot!;
}

test("a turn_result typed daemon.login_session_ended draws a card that says the fix, with no Sign in or Retry", () => {
  const events: EventRecord[] = [
    {
      seq: 1,
      at: 1_000,
      sessionId: SESSION,
      dir: "in",
      kind: "user_message",
      msg: { promptId: "p1", turnId: "t1", text: "run the tests" },
    },
    {
      seq: 2,
      at: 2_000,
      sessionId: SESSION,
      dir: "mux",
      kind: "turn_result",
      msg: {
        turnId: "t1",
        promptId: "p1",
        status: "failed",
        errorCode: "daemon.login_session_ended",
        errorSource: "acpmux",
        errorKind: "daemon.login_session_ended",
        errorText: TEXT,
        error: TEXT,
        recovery:
          "Quit and reopen cmux, or run `acpmux daemon shutdown` in a terminal and send your message again: acpmux then starts in the login you are in now. Your chats are kept.",
        details: { daemonSession: "100008", loginSession: "100012", agentMessage: "Not logged in · Please run /login" },
      },
    },
  ];
  const rows = turnView(replay(events).rows, new Set(), { now: 10_000 });
  const failed = rows.find((row) => row.kind === "turnSummary" && row.status === "failed");
  expect(failed?.errorCode).toBe("daemon.login_session_ended");
  expect(failed?.error).toBe(TEXT);

  const actions: TurnActions = {
    route: { harness: "claude", name: "Claude Code" },
    switchModel: () => {},
    reauthenticate: () => {},
    retryFailed: async () => undefined,
    resume: async () => {},
  };
  // The native Continue After Error command has nothing to run either.
  expect(errorRecovery(failed!, actions.route, actions)).toBeUndefined();

  const html = renderToStaticMarkup(
    <TurnActionsContext.Provider value={actions}>
      <TurnFooter row={failed!} />
    </TurnActionsContext.Provider>,
  );
  // Only the card: the footer row below it keeps the turn's own resend icon.
  const card = html.slice(html.indexOf("cv-turn-error"), html.indexOf("cv-turn-actions"));
  expect(card).toContain('data-failure-kind="login-ended"');
  expect(card).toContain(
    "Claude Code can’t read your Mac’s sign-ins after a log out or display crash. Quit and reopen cmux, then resend.",
  );
  expect(card).not.toContain("Sign in");
  expect(card).not.toContain("Retry");
  expect(card).not.toContain("Continue");
  expect(card).not.toContain("Switch model");
  expect(card).not.toContain("API key");
});
