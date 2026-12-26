import { expect, test } from "bun:test";
import { renderToStaticMarkup } from "react-dom/server";
import { CloudSignInLost } from "./CloudSignInLost";

const draw = (props: Partial<Parameters<typeof CloudSignInLost>[0]>) =>
  renderToStaticMarkup(
    <CloudSignInLost login="claude" said={false} onContinue={async () => undefined} onDismiss={() => {}} {...props} />,
  );

test("the notice names the login, keeps to what the chat has not said, and offers Continue only where it can send", () => {
  expect(draw({})).toContain("Cloud lost your Claude sign-in while this was running, so the work stopped.");
  expect(draw({})).toContain(">Continue</button>");
  expect(draw({ login: "codex" })).toContain("Cloud lost your OpenAI key");
  expect(draw({ said: true })).not.toContain("Cloud lost");
  // A pane that may not send: no Continue, so no words about it either.
  const watched = draw({ said: true, onContinue: undefined });
  expect(watched).toContain("Cloud lost your Claude sign-in");
  expect(watched).not.toContain("Continue");
});
