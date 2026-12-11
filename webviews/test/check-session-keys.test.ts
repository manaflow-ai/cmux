import { expect, test } from "bun:test";
import { findSessionKeyViolations, sessionKeyViolations } from "../scripts/check-session-keys";

// Leo, 2026-12-08: "are there other casees where it'd reload the chat? we basically never want that".
test("no agent pane view keys on the chat's session, harness or route", () => {
  expect(findSessionKeyViolations()).toEqual([]);
});

test("the checker catches a view keyed on the shown chat's session and passes list rows and chat keys", () => {
  const source = [
    "<ThreadTitle key={snapshot.sessionId} />",
    "<Goal key={`goal:${composerSnapshot.summary.sessionId}`} />",
    "<Tray key={shownSessionId} />",
    "<Minimap key={sessionId} />",
    "<Chip key={snapshot.summary?.harness} />",
    "<Kept key={snapshot.chatKey ?? snapshot.sessionId} />",
    "{children.map((child) => <Row key={child.sessionId} />)}",
    "<Mark key={harness} />",
  ].join("\n");
  expect(sessionKeyViolations("agent-session/x.tsx", source).map((violation) => violation.line)).toEqual([
    1, 2, 3, 4, 5,
  ]);
});
