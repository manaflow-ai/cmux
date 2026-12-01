// Leo, 2026-11-29 (ask-f2414f5c8e): "when i scroll to bottom in the condition of my messages dont auto
// scroll me to the bottom and then some messages come in and you start thinking then i scroll to the
// bottom it jolts me up a bit".
//
// That flow in a real WKWebView (macOS only), with no Playwright: the chat of
// test/agent-pane-return-after-send-no-jolt-browser.test.ts (40 finished turns, a stand-in acpmux),
// driven by scripts/measure/jolt-wkwebview.swift with real AppKit input. That means trackpad scroll
// gestures with their momentum phases, key events, and a mouse click on Jump to latest. This side
// starts the chat, answers the send with a turn, and streams its thinking until the driver is done.
//
//   swiftc -O scripts/measure/jolt-wkwebview.swift -o /tmp/jolt-wk && \
//   (cd webviews && bun scripts/agent-pane/jolt-wkwebview.ts /tmp/jolt-wk)
//
// Prints one `JOLT_WKWEBVIEW {json}` line per return (momentum, button): the largest fall of the
// scroller's offset over every frame of the return, and the final gap from the end in px.
import { papercutPane } from "../../test/support/papercutChat";
import { COMPOSER_EDITOR, MAIN_DOCK } from "../../src/agent-session/acpmux/composerSelectors";
import { JUMP_LATEST_SHOWN, TRANSCRIPT_ROW } from "../../src/agent-session/acpmux/transcriptSelectors";

const driver = process.argv[2] ?? "/tmp/jolt-wk";
let failed = false;
// Each return with the turn's thinking streaming and, as the control, with nothing streaming (a fall there
// too is the platform's momentum settle, not the pane), three times each.
const runs = Number(process.env.JOLT_RUNS ?? 3);
for (const stream of ["on", "off"])
  for (const by of ["momentum", "button"])
    for (let run = 0; run < runs; run++) {
      const pane = await papercutPane(
        () => {
          throw new Error("no Playwright browser here");
        },
        { turns: 40, running: false },
      );
      const thought = (text: string) => ({
        method: "session/update",
        params: {
          sessionId: "agent-1",
          update: { sessionUpdate: "agent_thought_chunk", content: { type: "text", text } },
        },
      });
      let thinking: ReturnType<typeof setInterval> | undefined;
      const child = Bun.spawn(
        [
          driver,
          "--url",
          pane.address(),
          "--by",
          by,
          "--stream",
          stream,
          "--selectors",
          JSON.stringify({ COMPOSER_EDITOR, MAIN_DOCK, JUMP_LATEST_SHOWN, TRANSCRIPT_ROW }),
        ],
        { stdout: "pipe", stderr: "inherit" },
      );
      const decoder = new TextDecoder();
      let buffered = "";
      for await (const chunk of child.stdout) {
        buffered += decoder.decode(chunk);
        let newline: number;
        while ((newline = buffered.indexOf("\n")) >= 0) {
          const line = buffered.slice(0, newline);
          buffered = buffered.slice(newline + 1);
          console.log(line);
          if (line === "SENT") {
            const before = pane.prompts.length;
            for (let wait = 0; wait < 200 && pane.prompts.length === before; wait++) await Bun.sleep(50);
            const promptId = (pane.prompts[before] as any)?._meta?.acpmux?.promptId as string;
            if (!promptId) console.error("jolt-wkwebview: the send reached no daemon prompt");
            pane.record("user_message", { text: "A long prompt", promptId, turnId: `turn-${promptId}` });
            pane.record("turn_started", {});
            let thoughts = 0;
            if (stream === "on")
              thinking = setInterval(
                () => pane.record("agent_thought_chunk", thought(`Reading the relay, step ${++thoughts}. `), "in"),
                120,
              );
          }
          if (line.startsWith("JOLT_WKWEBVIEW ")) {
            const result = JSON.parse(line.slice("JOLT_WKWEBVIEW ".length)) as {
              maxFall: number;
              cutFall: number;
              finalGap: number;
              reached: boolean;
              clickedBy: string;
              followWritesUp?: number;
            };
            console.log(
              `JOLT_ROW stream=${stream} by=${by} run=${run + 1} reached=${result.reached} fall=${result.maxFall} ` +
                `cutFall=${result.cutFall} followWritesUp=${result.followWritesUp ?? 0} gap=${result.finalGap}${result.clickedBy ? ` click=${result.clickedBy}` : ""}`,
            );
            if (stream === "on" && (result.cutFall > 1 || result.finalGap > 1 || !result.reached)) failed = true;
          }
        }
      }
      const code = await child.exited;
      clearInterval(thinking);
      await pane.close();
      if (code !== 0) {
        console.error(`jolt-wkwebview: driver exited ${code} (${by})`);
        failed = true;
      }
    }
process.exit(failed ? 1 : 0);
