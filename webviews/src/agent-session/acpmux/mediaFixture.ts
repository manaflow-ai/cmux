// l10n-allow-file: debug fixture messages, not shipped UI.
// A long chat whose turns carry screenshots, for `debug.agent_pane seed_rows` with `fixture: "media"`:
// each turn's tool returns a screenshot (its thumbnail beside the row, a larger preview on hover,
// ToolVisualPreview.tsx) and its reply shows a chart. A test rests the pointer on a preview and
// scrolls the transcript under it (test/agent-pane-media-hover-scroll-composer-still.test.ts).
import type { AcpmuxRow } from "./model";
import { syntheticRows } from "./synthetic";

/// A neutral picture (no app UI): a sign-in card on a light page, numbered so no two are alike.
function screenshot(turn: number): string {
  const svg =
    `<svg xmlns="http://www.w3.org/2000/svg" width="640" height="400" viewBox="0 0 640 400">` +
    `<rect width="640" height="400" fill="#f1f5f9"/>` +
    `<rect x="200" y="80" width="240" height="240" rx="12" fill="#ffffff" stroke="#cbd5e1"/>` +
    `<rect x="230" y="150" width="180" height="28" rx="6" fill="#e2e8f0"/>` +
    `<rect x="230" y="196" width="180" height="28" rx="6" fill="#e2e8f0"/>` +
    `<rect x="230" y="250" width="180" height="32" rx="6" fill="#3b82f6"/>` +
    `<text x="320" y="120" text-anchor="middle" font-size="18" fill="#0f172a">Step ${turn}</text>` +
    `</svg>`;
  return `data:image/svg+xml;base64,${btoa(svg)}`;
}

export function mediaRows(turns: number, at: number): AcpmuxRow[] {
  const rows: AcpmuxRow[] = [];
  for (const [index, row] of syntheticRows(turns * 3).entries()) {
    // The reply shows the screenshot it took, as a reply's image (ReplyImage).
    const text = row.kind === "assistant" ? `${row.text}\n\n![Step ${index}](${screenshot(index)})` : row.text;
    rows.push({ ...row, text, at: at + index * 1_000 });
    if (row.kind !== "user") continue;
    const turn = rows.length;
    rows.push({
      id: `media-activity-${turn}`,
      version: 1,
      at: at + index * 1_000 + 500,
      kind: "activity",
      toolCount: 1,
      items: [
        {
          kind: "tool",
          text: "Screenshot",
          tool: {
            id: `media-shot-${turn}`,
            title: "Take a screenshot",
            kind: "other",
            status: "completed",
            images: [screenshot(turn)],
          },
        },
      ],
    } as AcpmuxRow);
  }
  return rows;
}
