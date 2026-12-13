import type { Block } from "../src/session";
import { activityRowHoverTitle, activityRowLabel, groupTurns, summarizeTurnActivity } from "../src/turns";
import { measureVirtualRow, measureVirtualRowFromResize, scrollCompensationDelta, virtualFirstVisibleIndex, virtualRange } from "../src/hooks/useVirtualTurns";

(globalThis as any).location ??= { pathname: "/" };
const { DISCLOSURE_COLLAPSE_MS, DISCLOSURE_OPEN_MS, disclosureHeightKeyframes, disclosureShouldRender, disclosureSnapshotStyle } = await import("../src/components/Transcript");

const activity: Block[] = [
  { kind: "tool", toolId: "read", name: "cat", detail: "AGENTS.md", status: "ok" },
  { kind: "tool", toolId: "search", name: "rg", detail: "RepositoryPicker", status: "ok" },
  { kind: "tool", toolId: "list", name: "ls", detail: "Sources", status: "ok" },
  { kind: "files", files: [
    { path: "RepositoryPicker.tsx", adds: 1, dels: 1, status: "modified" },
    { path: "WorkspaceView.swift", adds: 2, dels: 0, status: "modified" },
  ] },
];

const summary = summarizeTurnActivity(activity);
if (summary !== "Edited 2 files, read 1 file, searched code, listed files, and ran 3 commands") {
  throw new Error(`unexpected summary: ${summary}`);
}
if (/Read 1 File|Searched Code|Listed Files|Ran 3 Commands/.test(summary)) {
  throw new Error(`summary regressed to title case: ${summary}`);
}
// Claude Code turn: only Bash calls are shell commands; structured tools are
// reported by what they did (regression: this read "ran 6 commands").
const claudeTurn: Block[] = [
  { kind: "tool", toolId: "g", name: "Grep", detail: "func runExport", status: "ok" },
  { kind: "tool", toolId: "r", name: "Read", detail: "/work/Export.swift", status: "ok" },
  { kind: "tool", toolId: "e1", name: "Edit", detail: "/work/Export.swift", status: "ok" },
  { kind: "tool", toolId: "b1", name: "Bash", detail: "swift test --filter ExportTests", description: "Run focused tests", status: "ok" },
  { kind: "tool", toolId: "e2", name: "Edit", detail: "/work/Row.swift", status: "ok" },
  { kind: "tool", toolId: "b2", name: "Bash", detail: "swift test --filter ExportTests", status: "ok" },
  { kind: "tool", toolId: "w", name: "WebFetch", detail: "https://example.com", status: "ok" },
];
const claudeSummary = summarizeTurnActivity(claudeTurn);
if (claudeSummary !== "Edited 2 files, read 1 file, searched code, ran 2 commands, and used 1 tool") {
  throw new Error(`unexpected Claude summary: ${claudeSummary}`);
}

const claudeLabels = claudeTurn.map((block) => activityRowLabel(block)).join("|");
if (claudeLabels !== "Searched func runExport|Read /work/Export.swift|Edited /work/Export.swift|Run focused tests|Edited /work/Row.swift|Ran command|Used WebFetch https://example.com") {
  throw new Error(`unexpected Claude activity labels: ${claudeLabels}`);
}
const longCommand = claudeTurn.find((block) => block.kind === "tool" && block.name === "Bash");
if (!longCommand || activityRowHoverTitle(longCommand) !== "swift test --filter ExportTests") {
  throw new Error("shell command should keep its full text for hover");
}
if (activityRowHoverTitle(activity[0]) !== undefined) {
  throw new Error("structured tool detail should not become a command hover title");
}
const heuristicConflict: Block = { kind: "tool", toolId: "shell-cat", name: "Bash", detail: "cat package.json", description: "Inspect package metadata", status: "ok" };
if (activityRowLabel(heuristicConflict) !== "Inspect package metadata") {
  throw new Error(`description should win over shell heuristics: ${activityRowLabel(heuristicConflict)}`);
}
const descriptionOnly: Block = { kind: "tool", toolId: "described", name: "Bash", description: "Run the focused suite", status: "running" };
if (activityRowLabel(descriptionOnly) !== "Run the focused suite") {
  throw new Error(`description-only shell calls should keep their description: ${activityRowLabel(descriptionOnly)}`);
}
const noDescription: Block = { kind: "tool", toolId: "bare-shell", name: "Bash", status: "running" };
if (activityRowLabel(noDescription) !== "Ran command") {
  throw new Error(`shell calls without detail or description should use fallback: ${activityRowLabel(noDescription)}`);
}

const labels = activity.map((block) => activityRowLabel(block));
if (labels.join("|") !== "Read AGENTS.md|Searched RepositoryPicker|Listed Sources|Edited 2 files") {
  throw new Error(`unexpected activity labels: ${labels.join("|")}`);
}

const groups = groupTurns([
  { kind: "user", text: "first" },
  ...activity,
  { kind: "assistant", text: "done", open: false },
  { kind: "footer", text: "1s" },
], "idle");
if (groups.length !== 1 || !groups[0].done || groups[0].activity.length !== activity.length) {
  throw new Error("turn grouping failed");
}
if (groups[0].assistant?.text !== "done") {
  throw new Error("single-segment turn lost its primary assistant");
}

const multiSegment = groupTurns([
  { kind: "user", text: "inspect" },
  { kind: "assistant", text: "I'll inspect the files first.", open: false },
  { kind: "tool", toolId: "read", name: "cat", detail: "src/turns.ts", status: "ok" },
  { kind: "assistant", text: "I found the issue and fixed it.", open: false },
  { kind: "footer", text: "2s" },
], "idle");
if (multiSegment.length !== 1) throw new Error("multi-segment turn split unexpectedly");
if (multiSegment[0].assistant?.text !== "I found the issue and fixed it.") {
  throw new Error(`primary assistant should be the final segment: ${multiSegment[0].assistant?.text}`);
}
const ordered = multiSegment[0].activity.map((block) => block.kind === "assistant" ? block.text : block.kind === "tool" ? block.detail : block.kind).join("|");
if (ordered !== "I'll inspect the files first.|src/turns.ts") {
  throw new Error(`intermediate assistant/tool order was not preserved: ${ordered}`);
}

const lateFiles = { kind: "files" as const, files: [{ path: "src/turns.ts", adds: 2, dels: 1, status: "modified" }] };
const assistantThenFiles = groupTurns([
  { kind: "user", text: "late files" },
  { kind: "assistant", text: "Final answer stays visible.", open: false },
  lateFiles,
  { kind: "footer", text: "3s" },
], "idle");
if (assistantThenFiles[0].assistant?.text !== "Final answer stays visible.") {
  throw new Error("late files before footer demoted the final assistant");
}
if (assistantThenFiles[0].activity.at(-1)?.kind !== "files") {
  throw new Error("late files before footer were not attached as activity");
}

const footerThenFiles = groupTurns([
  { kind: "user", text: "replay order" },
  { kind: "assistant", text: "Replay answer stays visible.", open: false },
  { kind: "footer", text: "4s" },
  lateFiles,
], "idle");
if (footerThenFiles[0].assistant?.text !== "Replay answer stays visible.") {
  throw new Error("files after footer demoted the final assistant");
}
if (!footerThenFiles[0].footer || footerThenFiles[0].activity.at(-1)?.kind !== "files") {
  throw new Error("footer-then-files replay order was not preserved");
}

const heights = new Map<number, number>([[0, 100], [1, 100], [2, 100], [3, 100]]);
const range = virtualRange(10, heights, 250, 300, 100, 1);
if (range.firstVisible !== 2 || range.start !== 1 || range.end < 5 || range.total !== 1000) {
  throw new Error(`unexpected virtual range: ${JSON.stringify(range)}`);
}
if (virtualFirstVisibleIndex(10, heights, 250, 100) !== 2) {
  throw new Error("first visible index should ignore overscan and follow the viewport top");
}
// Exact row-bottom boundary: the row ending at scrollTop is fully above the
// viewport, so the NEXT row anchors and the boundary row stays compensatable.
if (virtualFirstVisibleIndex(10, heights, 200, 100) !== 2) {
  throw new Error("scrollTop on a row's bottom edge should anchor the next row");
}
const measuredDelta = scrollCompensationDelta(1, 3, 100, 135, 260);
if (measuredDelta !== 35) {
  throw new Error(`measurement above anchor should compensate by exact delta, got ${measuredDelta}`);
}
const estimatedDelta = scrollCompensationDelta(1, 3, undefined, 220, 260);
if (estimatedDelta !== -40) {
  throw new Error(`first measurement above anchor should compensate against estimate, got ${estimatedDelta}`);
}
const visibleDelta = scrollCompensationDelta(3, 3, 100, 140, 260);
if (visibleDelta !== 0) {
  throw new Error(`measurement at/after anchor should not compensate, got ${visibleDelta}`);
}
const rowWithHeight = (getHeight: () => number) => ({
  getBoundingClientRect: () => ({ height: getHeight() }) as DOMRect,
  querySelector: () => null,
});
const overscanRange = virtualRange(10, heights, 450, 300, 100, 2);
if (overscanRange.start !== 2 || overscanRange.firstVisible !== 4) {
  throw new Error(`overscan range should expose unclamped first visible index: ${JSON.stringify(overscanRange)}`);
}
let overscanRowHeight = 130;
const overscanResizeState = {
  count: 10,
  heights: new Map<number, number>([[0, 100], [1, 100], [2, 100], [3, 100], [4, 100]]),
  measured: { current: { total: 500, count: 5 } },
  estimate: { current: 100 },
  scrollRef: { current: { scrollTop: 450 } as HTMLElement },
  bumpVersion: () => {},
};
if (!measureVirtualRow(3, rowWithHeight(() => overscanRowHeight), overscanResizeState)) {
  throw new Error("overscan row above the viewport should be measured");
}
if (overscanResizeState.scrollRef.current.scrollTop !== 480) {
  throw new Error(`overscan row above viewport should compensate scrollTop by resize delta, got ${overscanResizeState.scrollRef.current.scrollTop}`);
}
let visibleRowHeight = 130;
const visibleResizeState = {
  count: 10,
  heights: new Map<number, number>([[0, 100], [1, 100], [2, 100], [3, 100], [4, 100]]),
  measured: { current: { total: 500, count: 5 } },
  estimate: { current: 100 },
  scrollRef: { current: { scrollTop: 450 } as HTMLElement },
  bumpVersion: () => {},
};
if (!measureVirtualRow(4, rowWithHeight(() => visibleRowHeight), visibleResizeState)) {
  throw new Error("visible row resize should still update its cached height");
}
if (visibleResizeState.scrollRef.current.scrollTop !== 450) {
  throw new Error(`visible row resize should not compensate scrollTop, got ${visibleResizeState.scrollRef.current.scrollTop}`);
}
let scrollUpMountedHeight = 120;
const scrollUpMountState = {
  count: 10,
  heights: new Map<number, number>([[0, 100], [1, 100], [2, 100], [4, 100]]),
  measured: { current: { total: 400, count: 4 } },
  estimate: { current: 100 },
  scrollRef: { current: { scrollTop: 450 } as HTMLElement },
  bumpVersion: () => {},
};
if (!measureVirtualRow(3, rowWithHeight(() => scrollUpMountedHeight), scrollUpMountState)) {
  throw new Error("newly mounted scroll-up overscan row should measure against estimate");
}
if (scrollUpMountState.scrollRef.current.scrollTop !== 470) {
  throw new Error(`scroll-up mount above viewport should still compensate against estimate, got ${scrollUpMountState.scrollRef.current.scrollTop}`);
}
const remeasureVersions = { current: 0 };
let rowHeight = 340;
const rowEvents = new EventTarget();
const animatingRow = Object.assign(rowEvents, {
  getBoundingClientRect: () => ({ height: rowHeight }) as DOMRect,
  querySelector: (selector: string) => selector === '[data-disclosure-animating="true"]' ? ({} as Element) : null,
});
const remeasureState = {
  count: 2,
  heights: new Map<number, number>([[0, 100]]),
  measured: { current: { total: 100, count: 1 } },
  estimate: { current: 100 },
  scrollRef: { current: { scrollTop: 150 } as HTMLElement },
  bumpVersion: () => { remeasureVersions.current += 1; },
};
const remeasureVersionCount = () => remeasureVersions.current;
if (measureVirtualRowFromResize(0, animatingRow, remeasureState)) {
  throw new Error("ResizeObserver path should not remeasure while a disclosure is animating");
}
if (remeasureState.heights.get(0) !== 100 || remeasureVersionCount() !== 0) {
  throw new Error("ResizeObserver guard should leave the cached row height unchanged during animation");
}
animatingRow.addEventListener("virtual-row-remeasure", () => {
  measureVirtualRow(0, animatingRow, remeasureState);
});
animatingRow.dispatchEvent(new Event("virtual-row-remeasure"));
if (remeasureState.heights.get(0) !== rowHeight || remeasureVersionCount() !== 1) {
  throw new Error(`explicit disclosure remeasure should update while animating, got height ${remeasureState.heights.get(0)} versions ${remeasureVersionCount()}`);
}
if (remeasureState.scrollRef.current.scrollTop !== 390) {
  throw new Error(`remeasure above anchor should preserve scroll position with delta, got ${remeasureState.scrollRef.current.scrollTop}`);
}
if (!disclosureShouldRender(true, false) || !disclosureShouldRender(false, true) || disclosureShouldRender(false, false)) {
  throw new Error("disclosure presence state should keep children mounted while opening or closing only");
}
const interruptedOpen = disclosureHeightKeyframes(true, 42, 180);
if (interruptedOpen[0].height !== "42px" || interruptedOpen[1].height !== "180px") {
  throw new Error(`disclosure open should animate from current measured height to target: ${JSON.stringify(interruptedOpen)}`);
}
const interruptedClose = disclosureHeightKeyframes(false, 77, 180);
if (interruptedClose[0].height !== "77px" || interruptedClose[1].height !== "0px") {
  throw new Error(`disclosure close should animate from current measured height to zero: ${JSON.stringify(interruptedClose)}`);
}
// Browser verification is still needed for actual WAAPI cleanup timing; Bun has no animation engine here.
const midCloseSnapshot = disclosureSnapshotStyle("110px", 149, "0.42");
if (midCloseSnapshot.height !== "110px" || midCloseSnapshot.opacity !== "0.42") {
  throw new Error(`disclosure cleanup should preserve the mid-flight computed style: ${JSON.stringify(midCloseSnapshot)}`);
}
const reopenFromMidClose = disclosureHeightKeyframes(true, Number.parseFloat(midCloseSnapshot.height), 149, Number.parseFloat(midCloseSnapshot.opacity));
if (reopenFromMidClose[0].height !== "110px" || reopenFromMidClose[0].opacity !== 0.42 || reopenFromMidClose[1].height !== "149px") {
  throw new Error(`interrupted reopen should continue from current height instead of snap to start: ${JSON.stringify(reopenFromMidClose)}`);
}
const instantOpen = disclosureHeightKeyframes(true, 0, 149);
if (instantOpen[0].opacity !== 1 || instantOpen[1].opacity !== 1) {
  throw new Error(`opening disclosure must stay visible while height reveals: ${JSON.stringify(instantOpen)}`);
}
if (DISCLOSURE_OPEN_MS >= 100 || DISCLOSURE_COLLAPSE_MS >= 100) {
  throw new Error(`disclosure motion should complete within one perceptual beat: ${DISCLOSURE_OPEN_MS}/${DISCLOSURE_COLLAPSE_MS}ms`);
}

// cmux agent messages stay visible at the top of the turn they arrived in; a
// message that woke an idle agent, or continued it after its reply, starts a turn.
const messageBlocks = [
  { kind: "user", text: "cut the release" },
  { kind: "message", id: "m1", from: "coordinator", body: "Hold the tag." },
  { kind: "assistant", text: "Holding.", open: false },
  { kind: "footer", text: "" },
  { kind: "message", id: "m2", from: "reviewer", body: "Tag is clear." },
  { kind: "assistant", text: "Tagging now.", open: false },
  { kind: "message", id: "m3", from: "reviewer", body: "Also bump the docs." },
  { kind: "tool", toolId: "t", name: "Edit", detail: "docs.md", status: "ok" },
] as unknown as Block[];
const messageTurns = groupTurns(messageBlocks, "idle");
const turnShape = messageTurns.map((g) => ({ user: g.user?.text, messages: (g.messages ?? []).map((m) => m.id), activity: g.activity.length }));
const expectedShape = [
  { user: "cut the release", messages: ["m1"], activity: 0 },
  { user: undefined, messages: ["m2"], activity: 0 },
  { user: undefined, messages: ["m3"], activity: 1 },
];
if (JSON.stringify(turnShape) !== JSON.stringify(expectedShape)) {
  throw new Error(`agent messages grouped wrong: ${JSON.stringify(turnShape)}`);
}

const sameTurnMessages = groupTurns([
  { kind: "user", text: "keep these in order" },
  { kind: "message", id: "m1", from: "one", body: "first" },
  { kind: "message", id: "m2", from: "two", body: "second" },
  { kind: "message", id: "m3", from: "three", body: "third" },
  { kind: "assistant", text: "done", open: false },
], "idle");
if (JSON.stringify(sameTurnMessages[0]?.messages?.map((message) => message.id)) !== JSON.stringify(["m1", "m2", "m3"])) {
  throw new Error("agent messages in one turn lost their arrival order");
}

// A sender name is shown as written, even with replacement patterns in it.
const { agentMessageLabel } = await import("../src/components/Transcript");
if (agentMessageLabel("a$&b", ["en"]) !== "Message from a$&b") {
  throw new Error(`sender label mangled: ${agentMessageLabel("a$&b", ["en"])}`);
}

console.log("turn summary and virtualization: OK");
