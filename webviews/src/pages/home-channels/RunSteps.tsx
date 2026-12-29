import type { ReactNode } from "react";
// Shared by the run sheet and the full inline transcript; every stored step stays in order.
import { memo, useMemo } from "react";
import { Markdown } from "../../agent-session/acpmux/conversation/Markdown";
import { UrlChip } from "../../agent-session/acpmux/chips/LinkChips";
import { detailParts, showsThoughts, type ChatDetail } from "../../agent-session/acpmux/chatDetail";
import { HomeToolGroup } from "./HomeToolGroup";
import { useT as usePaneT } from "../../agent-session/acpmux/i18n";
import { runBlocks } from "./runBlocks";
import { safeLink } from "./runs";
import type { HomeRun, HomeRunStep } from "./types";

export const RunSteps = memo(function RunSteps({
  run,
  steps,
  agentNames,
  detail,
}: {
  run: HomeRun;
  steps: readonly HomeRunStep[];
  agentNames: ReadonlyMap<string, string>;
  /** The inline transcript's ladder level; the run sheet passes none and opens tool groups. */
  detail?: ChatDetail;
}) {
  const parts = detail ? detailParts(detail) : undefined;
  const blocks = useMemo(() => runBlocks(run, steps), [run, steps]);
  const byId = useMemo(() => {
    const map = new Map<string, HomeRunStep>();
    for (let i = 0; i < steps.length; i += 1) {
      const step = steps[i]!;
      map.set(step.id, step);
    }
    return map;
  }, [steps]);
  const stepLinks = (step: HomeRunStep) => {
    if (step.links.length === 0) return false;
    let chips: ReactNode[] | null = null;
    for (let index = 0; index < step.links.length; index += 1) {
      const link = step.links[index]!;
      if (!safeLink(link.url)) continue;
      if (chips === null) chips = [];
      chips.push(
        <UrlChip key={`${index}-${link.url}`} href={link.url} target="_blank">
          {link.label}
        </UrlChip>,
      );
    }
    return chips !== null && <p className="lg-run-links">{chips}</p>;
  };
  // Links and pictures of tool steps go after their block (the agent pane's rows draw the call).
  const toolStepsFor = (items: readonly { tool?: { id: string } }[] | undefined, onlyExtras: boolean) => {
    const out: HomeRunStep[] = [];
    if (!items) return out;
    for (let i = 0; i < items.length; i += 1) {
      const tool = items[i]!.tool;
      if (!tool) continue;
      const step = byId.get(tool.id);
      if (step && (!onlyExtras || step.links.length > 0 || step.attachments.length > 0)) out.push(step);
    }
    return out;
  };
  const extras = (block: (typeof blocks)[number]) => {
    if (block.kind !== "tools") return null;
    const owned = toolStepsFor(block.row.items, true);
    return owned.map((step) => (
      <div key={`extras-${step.id}`} className="lg-run-extras">
        {stepLinks(step)}
        {step.attachments.length > 0 && (
          <p className="lg-run-files">
            {step.attachments.map((file, index) => (
              <span key={`${index}-${file.hash}`} className="hc-chip attachment">
                <span className="hc-chip-title">{file.name}</span>
              </span>
            ))}
          </p>
        )}
      </div>
    ));
  };
  return (
    <>
      {blocks.map((block) =>
        block.kind === "tools" ? (
          <div key={block.key} className="lg-run-block">
            <HomeToolGroup
              row={block.row}
              steps={toolStepsFor(block.row.items, false)}
              agentNames={agentNames}
              collapsed={parts ? !parts.toolsOpen : false}
            />
            {extras(block)}
          </div>
        ) : block.kind === "thought" ? (
          // Normal draws no reasoning for most harnesses; Thinking, Verbose, and Gemini /
          // Antigravity runs keep thoughts (chatDetail.ts `showsThoughts`).
          detail && !showsThoughts(detail, { harness: run.harness, model: run.model }) ? null : (
            <Thought key={block.key} text={block.step.text ?? ""} open={parts?.thoughtsOpen ?? false} />
          )
        ) : (
          <div key={block.key} className={`lg-run-block ${block.kind}`}>
            {block.step.text && (
              <Markdown className="hc-md" messageAt={block.step.at}>
                {block.step.text}
              </Markdown>
            )}
            {stepLinks(block.step)}
          </div>
        ),
      )}
    </>
  );
});

/** Thoughts use the same folded disclosure in the sheet and inline transcript. */
function Thought({ text, open }: { text: string; open: boolean }) {
  const t = usePaneT();
  if (!text.trim()) return null;
  return (
    <details className="lg-run-block thought" open={open}>
      <summary>{t("tools.thought")}</summary>
      <p dir="auto">{text.trim()}</p>
    </details>
  );
}
