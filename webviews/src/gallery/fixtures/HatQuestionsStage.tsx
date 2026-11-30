// l10n-allow-file: gallery fixtures (questions, stage composer), not shipped UI.
// The agent's questions in the composer hat (agent-session/acpmux/question/HatQuestions.tsx) over a
// stand-in composer: three questions wait (the chat's own, a tagged [physical] ask, a started chat's),
// the pager steps through them, a click answers one, and a reply typed in the composer withdraws the
// chat's own question, which then leaves the hat (Leo, 2026-11-07: "the composer hat can become a
// dual thing where you can go through it and, like, click left and right through things and be able
// to answer things as they come").
import { useLayoutEffect, useState, type CSSProperties } from "react";
import {
  HatQuestions,
  type HatQuestionActions,
  type HatReplyLook,
} from "../../agent-session/acpmux/question/HatQuestions";
import type { HatQuestion } from "../../agent-session/acpmux/question/hatModel";

export const STAGE_QUESTIONS: readonly HatQuestion[] = [
  {
    id: "perm-own",
    source: "own",
    tag: "taste",
    prompt: "Which auth method should the API use?",
    answers: [
      { id: "oauth", label: "OAuth 2.0" },
      { id: "keys", label: "API keys" },
      { id: "passkeys", label: "Passkeys" },
    ],
    typed: true,
  },
  {
    id: "next:row-1",
    source: "nextStep",
    tag: "physical",
    prompt: "Can you create that key and run the command?",
    detail: "It needs your hardware key; I'll wait for the output.",
    answers: [
      { id: "Yes", label: "Yes", key: "recap.yes" },
      { id: "Not now", label: "Not now", key: "recap.notNow" },
    ],
    typed: true,
  },
  {
    id: "acpmux:perm-child",
    source: "child",
    sessionId: "child",
    who: "From claude-pool-coord: coord-deputy left real product asks open",
    prompt:
      "[irreversible] The build Mac's uplink is still saturated (round trips about 5 s, down from 11.5 s), which keeps GitHub calls from that Mac slow. Move its builds?",
    answers: [],
    typed: false,
  },
];

/// A started chat's question as Leo met it (2026-11-10): who asks and what about, a question longer
/// than two lines, a recommended choice, and Other. Answered here, in the hat.
export const CHILD_QUESTION: HatQuestion = {
  id: "acpmux:perm-cleanup",
  source: "child",
  sessionId: "coord-deputy",
  who: "coord-deputy",
  about: "Cleanup",
  prompt:
    "The uplink on the build Mac is still saturated (round trips about 5 s, down from 11.5 s), which keeps GitHub calls from that Mac slow. Two stale worktrees from the last run hold 40 GB there and keep the disk at its floor. Remove both now, or leave them for the owner to look at first?",
  answers: [
    { id: "Remove both (Recommended)", label: "Remove both", recommended: true },
    { id: "Leave them", label: "Leave them" },
  ],
  typed: true,
};

/// The ask Leo could not read (2026-11-11): a coordinator's [irreversible] deploy ask whose head and
/// line under the question were cut mid-word. More opens all of it.
export const LONG_ASK: HatQuestion = {
  id: "acpmux:perm-deploy",
  source: "child",
  sessionId: "coord",
  who: "From claude-pool-coord: coord-deputy needs a decision before the nightly promote window closes",
  about: "Production deploy",
  prompt:
    "[irreversible] Promote tonight's nightly to everyone now? It carries the session store migration, which rewrites every saved chat on first launch and cannot be rolled back once a machine has run it.",
  detail:
    "The canary group ran it for six hours with no crash reports; two machines took about forty seconds on first launch while the store was rewritten.",
  answers: [
    { id: "Promote now", label: "Promote now" },
    { id: "Wait for the morning", label: "Wait for the morning", recommended: true },
  ],
  typed: true,
};

/// The same ask, short enough to show whole: no More.
export const SHORT_ASK: HatQuestion = {
  ...LONG_ASK,
  id: "acpmux:perm-deploy-short",
  who: "coord-deputy",
  prompt: "[irreversible] Promote tonight's nightly now?",
  detail: "The canary ran it for six hours.",
};

export function HatQuestionsStage({
  count = 3,
  look,
  child = false,
  replyLook,
  refuse = false,
  dismissLook,
  first,
  ask,
  pagerLook,
}: {
  /// One deploy ask: long (its head and tail cut until More) or short (shown whole).
  ask?: "long" | "short";
  count?: number;
  look?: "band" | "line" | "chip";
  /// Leo's case: one started chat's question, answered in the hat.
  child?: boolean;
  replyLook?: HatReplyLook;
  /// The host refuses the answer (the band says so and takes input again).
  refuse?: boolean;
  dismissLook?: "hover" | "always" | "corner";
  /// Which question leads: the stills of the started chat's question start on it.
  first?: "child";
  /// The pager's spacing look (`<html data-pager-look>`, hatQuestions.css; docs/cmux-next/ui-guidelines.md).
  pagerLook?: "before" | "gap" | "roomy";
}) {
  useLayoutEffect(() => {
    if (!pagerLook) return;
    document.documentElement.dataset.pagerLook = pagerLook;
    return () => {
      delete document.documentElement.dataset.pagerLook;
    };
  }, [pagerLook]);
  const start = (): readonly HatQuestion[] => {
    if (ask) return [ask === "long" ? LONG_ASK : SHORT_ASK];
    if (child) return [CHILD_QUESTION];
    const some = STAGE_QUESTIONS.slice(0, count);
    return first === "child"
      ? [...some.filter((q) => q.source === "child"), ...some.filter((q) => q.source !== "child")]
      : some;
  };
  const [questions, setQuestions] = useState<readonly HatQuestion[]>(start);
  const [draft, setDraft] = useState("");
  const [log, setLog] = useState<string[]>([]);
  const drop = (id: string, why: string) => {
    setQuestions((now) => now.filter((question) => question.id !== id));
    setLog((now) => [...now, why]);
  };
  const actions: HatQuestionActions = {
    // The source says it is over a moment after the click, as acpmux's decision record does.
    answer: (question, answer) =>
      new Promise((resolve, reject) =>
        setTimeout(() => {
          if (refuse) return reject(new Error("refused"));
          drop(question.id, `answered: ${answer.label}`);
          resolve(undefined);
        }, 120),
      ),
    reply: (question, text) =>
      new Promise((resolve, reject) =>
        setTimeout(() => {
          if (refuse) return reject(new Error("refused"));
          drop(question.id, `replied: ${text}`);
          resolve(undefined);
        }, 120),
      ),
    type: () => document.querySelector<HTMLInputElement>("[data-stage-composer]")?.focus(),
    showCard: () => undefined,
    open: (question) => setLog((now) => [...now, `opened ${question.who ?? ""}`]),
    dismiss: (question) => drop(question.id, `dismissed: ${question.prompt.slice(0, 24)}`),
  };
  return (
    <div style={{ display: "flex", flexDirection: "column", height: "100vh", background: "var(--agent-page-bg)" }}>
      <div
        style={{
          display: "flex",
          gap: "var(--ds-space-2)",
          padding: "var(--ds-space-2)",
          borderBottom: "1px solid var(--agent-border)",
        }}
      >
        <button type="button" data-stage="reset" onClick={() => setQuestions(start())}>
          Three wait
        </button>
        <button type="button" data-stage="clear" onClick={() => setQuestions([])}>
          None wait
        </button>
        <output data-stage-log="">{log.join(" · ")}</output>
      </div>
      <main
        className="acpmux-main"
        data-dock="float"
        style={{ position: "relative", flex: 1, minHeight: 0, display: "flex", flexDirection: "column" }}
      >
        <div style={{ flex: 1 }} />
        <div className="acpmux-dock" style={{ "--cv-inset": "16px" } as CSSProperties}>
          {questions.length > 0 && (
            <HatQuestions
              questions={questions}
              actions={actions}
              look={look}
              replyLook={replyLook}
              dismissLook={dismissLook}
            />
          )}
          <div className="acpmux-composer">
            <form
              className="acpmux-composer-box"
              style={{
                margin: "0 16px 16px",
                height: 72,
                borderRadius: 12,
                padding: 12,
                boxSizing: "border-box",
                background: "var(--acpmux-composer-tray)",
                boxShadow: "inset 0 0 0 1px var(--agent-border)",
              }}
              onSubmit={(event) => {
                event.preventDefault();
                if (!draft.trim()) return;
                // A typed reply withdraws the chat's own waiting question (App.tsx withdrawForTypedReply).
                const own = questions.find((question) => question.source === "own");
                if (own) drop(own.id, `answered in chat: ${draft}`);
                setDraft("");
              }}
            >
              <input
                data-stage-composer=""
                aria-label="Message"
                value={draft}
                placeholder="Message"
                onChange={(event) => setDraft(event.target.value)}
                style={{ width: "100%", border: 0, background: "none", color: "var(--agent-text)", font: "inherit" }}
              />
            </form>
          </div>
        </div>
      </main>
    </div>
  );
}
