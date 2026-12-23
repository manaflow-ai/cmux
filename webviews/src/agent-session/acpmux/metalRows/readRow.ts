// A row with a card or context of its own, read from what its component drew (CapturedRow.tsx): its
// words, its counts, its buttons. A button is `b<n>`, the nth one in the row, so a press finds the
// same one in the row React has on screen.
import { firstLine } from "../../../ui/titleTooltips";
import { commandFolder } from "../conversation/commandFolder";
import { menuPartAt } from "../conversation/menuParts";
import { turnFiles } from "../diff";
import type { AcpmuxRow } from "../model";
import { agentTone } from "../subagents/agentTones";
import { callsInk, commandWords, tokensInk } from "./cmdInk";
import { filePatch } from "./fileChange";
import type { TakeMarkdown } from "../conversation/markdownReads";
import type { DrawnPictures } from "../conversation/pictureReads";
import type { Words } from "./md/replies";
import type { Translate } from "../i18n";
import { REPLY, replyOf } from "./laid";
import { shotsUnder } from "./md/pictures";
import { detailRows, type CallDetail, outputFold, type OutputText, renderedOutput, resultId } from "./callDetail";
import type { InputField } from "../conversation/toolInputFields";
import type { Laid } from "./face";
import type { MetalButton, MetalClock, MetalRow } from "./schema";

const PRESSABLE = "button, summary, a[href]";
// The hint to run a command in the background is seen only with the pointer on its line (BackgroundHint.tsx).
const SKIPPED = "[aria-hidden='true'], [inert], [hidden], svg, .cv-tool-error, .cv-tool-error__inline, .cv-command__bg";

const LOOKS = ["value", "tree", "markdown"] as const;

/** What a line can have that the app has no drawing of its own for: a name's chip, an agent's mark, a card in small, what stands at
 * a call's end (`MetalMarks`, which the page tells only of the calls it draws without a component). */
const MARKED =
  ".cv-agent-tag, .cv-sender-icon, .cv-model-switch__side, .cv-reaction-mark, .cv-command__approved, svg:not([data-icon])";

/** What a message's line opens to, in each of its forms (AgentMessageRow.tsx, IncomingMessageCard.tsx, QueuedMessageCard.tsx). */
const OPENED = ".cv-agentmsg__open, .cv-received__body, .cv-received__text, .cv-received__details, .cv-message__note";

/** Cards that are drawn as the page lays them out, whatever they hold. */
const WHOLE =
  ".acpmux-btw-note, .cv-agent-pair, .cv-forum-call__thread, .cv-forum-call__hits, .cv-video-frames, .cv-web-sources";

/** The lines of an opened server call (McpCallRows.tsx) that are drawn as no other `note` is. */
const NOTES = {
  name: ".cv-mcp-call__name",
  raw: ".cv-cmux-exec__raw .cv-subsession__toggle",
} as const;

/** How far under an opened message's card what follows it stands (AgentMessageRow.css `.cv-agentmsg__open`), and in from the
 * column's left, on the card's edge. */
const UNDER_CARD = 12;
const CARD_EDGE = 16;

/** From what is over a status line under a bubble to its words (conversation.css `.cv-user__status`). */
const STATUS_GAP = 4;

/** The nth such line that says how the prompt came. */
export const noteUnder = (row: string, at: number) =>
  ({ id: `${row}:note:${at}`, above: STATUS_GAP, trailing: true }) as const;

const APART =
  ".cv-worked__own, .cv-worked__time, .cv-command__elapsed, .acpmux-sender__host, .cv-message-group__senders";
const PREVIEW = ".cv-agentmsg__preview:not(:empty), .cv-received__preview, .cv-msgline__preview";

/** What has rows of its own (`Reader.visit`), or cannot be drawn from where its words and boxes are. */
const KNOWN = [
  ".cv-turn-error, .cv-turn-note, .acpmux-edited, .cv-received, .cv-agentmsg, .cv-worked, .cv-turn-actions, .cv-tool, .cv-user",
  ".cv-mcp-call, .cv-tool-detail, .cv-shell, .cv-tool-group:not(.is-flat), .cv-md, pre",
  ...Object.values(NOTES),
  "iframe, video, canvas, img, input, textarea",
].join(", ");

export const pressables = (root: ParentNode): HTMLElement[] => [...root.querySelectorAll<HTMLElement>(PRESSABLE)];

/** Words as the person reads them: hidden copies, glyphs and controls left out. */
function words(node: Element | null | undefined, without = SKIPPED): string {
  if (!node) return "";
  let out = "";
  const visit = (at: Node) => {
    if (at.nodeType === 3) out += at.textContent ?? "";
    if (!(at instanceof Element) || at.matches(without)) return;
    // What stands off the words before it by a gap, not by a character.
    if (at.matches(".cv-worked__count")) out += " · ";
    else if (at.matches(APART)) out += " ";
    at.childNodes.forEach(visit);
  };
  node.childNodes.forEach(visit);
  return out.replace(/\s+/g, " ").trim();
}

/** What `node`'s tooltip says, a line as the page shows it (ui/titleTooltips.ts). */
const tipOf = (node: Element | null | undefined) => firstLine(node?.getAttribute("title") ?? "");

/** The part of `label` that Find reads in `node`, whose words it is (`data-find-skip`). */
function findIn(node: Element, label: string, without = SKIPPED): Pick<MetalRow, "find"> {
  const read = node.closest("[data-find-skip]") ? "" : words(node, `${without}, [data-find-skip]`);
  const at = read ? label.indexOf(read) : -1;
  return at < 0 ? {} : { find: [at, at + read.length] };
}

const counts = (node: Element) =>
  [...node.querySelectorAll(".acpmux-diff-add, .acpmux-diff-del, .cv-edit-diff__add, .cv-edit-diff__del")].map(
    (count) => count.textContent?.trim() ?? "",
  );

const icon = (node: Element | null | undefined) =>
  node?.querySelector("svg[data-icon]")?.getAttribute("data-icon") ?? undefined;
const isOpen = (node: Element) =>
  node.getAttribute("aria-expanded") === "true" ||
  (node.tagName === "SUMMARY" && node.closest("details")?.open === true);

/** The card's `wrap`, when its block has the choice. */
function wrapped(card: Element): Pick<MetalRow, "wrap"> {
  const wrap = card.querySelector("[data-wrap]")?.getAttribute("data-wrap");
  return wrap ? { wrap: wrap === "true" } : {};
}

const TIME = /(?:\d+h ?)?(?:\d+m ?)?\d+s$|\d+m$|\d+h(?: \d+m)?$/;
const seconds = (time: string) =>
  [...time.matchAll(/(\d+)([hms])/g)].reduce(
    (sum, [, n, unit]) => sum + Number(n) * (unit === "h" ? 3600 : unit === "m" ? 60 : 1),
    0,
  );

/** The clock the shown time came from; `last` is kept while the time it gives reads the same. */
function clockOf(label: string, last: MetalClock | undefined, now: number): { label?: string; clock?: MetalClock } {
  const time = TIME.exec(label)?.[0];
  if (!time) return { label };
  const before = label.slice(0, label.length - time.length);
  const base = now - seconds(time) * 1000;
  if (last && last.before === before && Math.abs(last.base - base) < 1500) return { clock: last };
  return { clock: { before, after: "", base } };
}

type Reading = {
  row: AcpmuxRow;
  id: string;
  last: ReadonlyMap<string, MetalRow>;
  now: number;
  t: Translate;
  /** What each `Markdown` in it was drawn from; without it a card's Markdown is its words. */
  markdown?: { get(host: Element): Parameters<TakeMarkdown>[1] | undefined };
  /** The pictures of each call's line, by its wrapper. */
  pictures?: { get(host: Element): DrawnPictures | undefined };
  /** Lays out what `node` draws, without what it opens to (face.ts); undefined where it cannot be. */
  face?: (node: Element, without: string, press: (node: Element) => string | undefined) => Laid | undefined;
};

class Reader {
  readonly rows: MetalRow[] = [];
  /** The Markdown its rows show. */
  readonly words: Words[] = [];
  private inset = false;
  private indent = 0;
  /** What the next row is numbered after. */
  private of: { id: string; rows: number };
  private readonly targets: Map<HTMLElement, number>;
  constructor(
    root: Element,
    private readonly from: Reading,
  ) {
    this.targets = new Map(pressables(root).map((node, at) => [node, at]));
    this.of = { id: from.id, rows: 0 };
  }

  visit(node: Element): void {
    if (node.matches(SKIPPED)) return;
    if (node.matches(".cv-turn-error, .cv-turn-note")) return this.error(node);
    if (node.matches(".acpmux-edited")) return this.edited(node);
    if (node.matches(".cv-agentmsg[data-direction='sent']")) return this.sent(node);
    if (node.matches(".cv-received, .cv-agentmsg")) return this.received(node);
    if (node.matches(".cv-worked")) return this.worked(node);
    if (node.matches(".cv-turn-actions")) return this.footer(node);
    if (node.matches(".cv-tool")) return this.line(node);
    if (node.matches(".cv-user")) return this.status(node);
    if (node.matches(".cv-mcp-call")) return this.call(node);
    if (node.matches(".cv-tool-detail")) return this.detail(node);
    if (node.matches(".cv-shell") && this.shell(node)) return;
    if (node.matches(WHOLE) && this.whole(node)) return;
    if (node.matches(".cv-tool-group:not(.is-flat)")) return this.group(node);
    if (node.matches(".cv-md") && this.markdown(node, "text")) return;
    if (node.matches("pre")) return this.add({ k: "text", text: `\`\`\`\n${node.textContent ?? ""}\n\`\`\`` });
    if (!node.matches(Object.values(NOTES).join()) && !node.querySelector(KNOWN) && this.whole(node)) return;
    const own = [...node.childNodes].some((child) => child.nodeType === 3 && child.textContent?.trim());
    if (own || node.matches(`p, output, label, ${PRESSABLE}`) || node.children.length === 0) return this.note(node);
    for (const child of node.children) this.visit(child);
  }

  /** `node` as the page lays it out, in a row of its own; false where that cannot be known. */
  private whole(node: Element): boolean {
    const label = words(node);
    const laid = this.from.face?.(node, "", this.press);
    if (!laid) return false;
    // One that shows nothing takes no row.
    if (!laid.face.at.length) return true;
    laid.face.h += laid.below;
    this.add({
      k: "face",
      ...(label && { label, ...findIn(node, label) }),
      face: laid.face,
      ...((this.rows.length > 0 || laid.above > 0) && { above: laid.above }),
    });
    return true;
  }

  /** What the line `node` draws, without what it opens to. */
  private face(node: Element, without = "[hidden]"): Pick<MetalRow, "face"> {
    const face = this.from.face?.(node, without, this.press)?.face;
    return face ? { face } : {};
  }

  /** The press of a button, or of a line that toggles as a whole: its toggle's. */
  private readonly press = (node: Element): string | undefined => {
    if (node.matches(".cv-received__reply")) return REPLY;
    if (node.matches(PRESSABLE)) return this.action(node);
    return this.action(node.querySelector("[aria-expanded]:not([aria-haspopup])"));
  };

  private add(row: Omit<MetalRow, "id" | "v"> & { id?: string }): void {
    const { indent, of } = this;
    const id = row.id ?? (of.rows ? `${of.id}:${of.rows}` : of.id);
    of.rows++;
    this.rows.push({ ...row, id, v: 0, ...(indent && { indent }), ...(this.inset && { inset: true as const }) });
  }

  /** What `draw` adds for the opened row `id` is numbered by itself: the rows after it keep their ids. */
  private inside(id: string, draw: () => void): void {
    const { of } = this;
    this.of = { id: `${id}:open`, rows: 0 };
    draw();
    this.of = of;
  }

  /** Each Markdown in `node` as a row of its own; false when it has none that is known. */
  private markdown(node: Element, k: "text" | "body"): boolean {
    const { markdown } = this.from;
    if (!markdown) return false;
    const hosts = node.matches(".cv-md") ? [node] : [...node.querySelectorAll(".cv-md")];
    const drawn = hosts.flatMap((host) => markdown.get(host) ?? []);
    for (const one of drawn) {
      this.add({ k });
      this.words.push({ ...one, id: this.rows.at(-1)!.id });
    }
    return drawn.length > 0;
  }

  /** An opened group with a hairline at its left. */
  private group(node: Element): void {
    this.inset = true;
    for (const child of node.children) this.visit(child);
    this.inset = false;
  }

  private action(node: Element | null | undefined): string | undefined {
    const at = node ? this.targets.get(node as HTMLElement) : undefined;
    return at === undefined ? undefined : `b${at}`;
  }

  /** Button `id` as it was read last. */
  private was(id: string): MetalButton | undefined {
    for (const { buttons } of this.from.last.values())
      for (const button of buttons ?? []) if (button.id === id) return button;
    return undefined;
  }

  private buttons(within: Element, without?: string): MetalButton[] {
    return pressables(within).flatMap((node) => {
      if (without && node.closest(without)) return [];
      const id = this.action(node)!;
      // A Copy whose words the clipboard took says so for a moment, which the app says by itself.
      const was = node.hasAttribute("data-copied") ? this.was(id) : undefined;
      if (was) return [was];
      const title = tipOf(node);
      const named = words(node) || node.getAttribute("aria-label") || title;
      const glyph = icon(node);
      if (!named) return [];
      const tip = title === named ? "" : title;
      const said = node.getAttribute("aria-describedby");
      const help = said && within.querySelector(`[id="${said}"]`)?.textContent;
      // One that cannot be pressed has why in its name too.
      const label = tip && named.endsWith(`: ${tip}`) ? named.slice(0, -tip.length - 2) : named;
      const button: MetalButton = { id, label };
      if (glyph) button.icon = glyph;
      if (node.matches(".cv-turn-error__primary")) button.primary = true;
      if (node.matches(":disabled, [aria-disabled='true']")) button.disabled = true;
      if (tip) button.tip = tip;
      if (help) button.help = help;
      if (node.matches("[aria-pressed='true']")) button.on = true;
      if (node.matches("[aria-haspopup]")) button.menu = true;
      return [button];
    });
  }

  private note(node: Element): void {
    const label = words(node);
    if (!label) return;
    const press = node.matches(PRESSABLE) ? this.action(node) : undefined;
    const look = (["name", "raw"] as const).find((one) => node.matches(NOTES[one]));
    this.add({
      k: "note",
      label,
      ...findIn(node, label),
      ...(look && { look }),
      ...(look === "raw" && { icon: icon(node) }),
      ...(press && { toggle: press }),
      ...(press && isOpen(node) && { open: true as const }),
      ...(!look && node.querySelector(MARKED) && this.face(node)),
    });
  }

  private line(node: Element): void {
    const text = node.querySelector(".cv-tool__text") ?? node;
    const without = `${SKIPPED}, .cv-tool__failed, .cv-command__failed, .cv-tool__counts`;
    const label = words(text, without);
    if (!label) return;
    const opens = ".is-toggle, [aria-expanded]";
    const pressed = node.matches(opens) ? node : node.querySelector(opens);
    const toggle = this.action(pressed);
    const changed = counts(node);
    const word = words(node.querySelector(".cv-tool__failed, .cv-command__failed"));
    this.add({
      k: "line",
      icon: icon(node.querySelector(".cv-tool__icon")) ?? "tool.group",
      label,
      ...findIn(text, label, without),
      ...(node.matches(".is-live") && { state: "running" as const }),
      ...(word && { word }),
      ...(changed.length > 0 && { counts: changed }),
      ...(toggle && { toggle }),
      ...(toggle && pressed && isOpen(pressed) && { open: true as const }),
      ...(node.querySelector(MARKED) && this.face(node)),
    });
    const drawn = node.parentElement && this.from.pictures?.get(node.parentElement);
    if (!drawn) return;
    const { id, open = false } = this.rows.at(-1)!;
    this.words.push({ ...shotsUnder(id, drawn.sources, drawn.label, open), place: { scope: null } });
  }

  /** An opened command's card, drawn with the line over it; false when no line opened it. */
  private shell(node: Element): boolean {
    const line = this.rows.at(-1);
    const { command, output } = menuPartAt(node) ?? {};
    if (line?.k !== "line" || !line.open || line.cmd !== undefined || command === undefined) return false;
    const said = (part: string) => words(node.querySelector(`.cv-shell__${part}`));
    const [folder, took, exit] = [said("folder"), said("time"), said("exit")];
    Object.assign(line, {
      ...commandWords(commandFolder(command).rest),
      ...(output && { text: output, fold: outputFold(this.from.t) }),
      ...(folder && { folder }),
      ...(took && { took }),
      ...(exit && { exit }),
      ...wrapped(node),
    } satisfies Partial<MetalRow>);
    for (const foot of node.querySelectorAll(".cv-bgtask__foot")) this.visit(foot);
    return true;
  }

  /** An opened call's Input and Output (ToolDetail.tsx), with what a caller has over and under them (an MCP call's name, Raw). */
  private detail(node: Element): void {
    const line = this.rows.filter(({ k }) => k === "line").at(-1)?.id ?? this.from.id;
    const parts = [...node.children].filter((child) => child.matches(".cv-tool-detail__part"));
    const head = (part: Element) => words(part.querySelector(".cv-tool-detail__head"), `${SKIPPED}, button`);
    const { markdown } = this.from;
    const values = new Map<string, Element>();
    const detail: CallDetail = {};
    for (const part of parts) {
      const fields = [...part.querySelectorAll(".cv-tool-detail__field")].map((field): InputField => {
        const key = field.querySelector(".cv-tool-detail__key")?.textContent ?? "";
        const value = field.querySelector(".cv-tool-detail__value")!;
        const look = LOOKS.find((one) => value.matches(`.is-${one}`)) ?? "prose";
        const rendered = value.querySelector(".cv-md");
        if (rendered) values.set(`${line}:in:${key}`, rendered);
        return { key, text: value.textContent ?? "", look };
      });
      if (fields.length) detail.input = { head: head(part), fields };
      else {
        const [copy] = this.buttons(part.querySelector(".cv-tool-detail__head")!);
        detail.output = { head: head(part), ...this.output(part, resultId(line)), copy };
      }
    }
    let placed = false;
    for (const child of node.children) {
      if (!parts.includes(child)) this.visit(child);
      else if (!placed) {
        placed = true;
        for (const row of detailRows(line, detail)) this.add(row);
      }
    }
    for (const [id, host] of values) {
      const drawn = markdown?.get(host);
      if (drawn) this.words.push({ ...drawn, id });
    }
  }

  /** What came back in the output card of `part`, for row `id`. */
  private output(part: Element, id: string): OutputText {
    const { t, markdown } = this.from;
    const card = part.querySelector(".cv-tool-output-card");
    const text = card ? menuPartAt(card)?.output : undefined;
    const rendered = card?.querySelector(".cv-tool-output__markdown .cv-md");
    const all = rendered && card!.querySelector(".cv-output-more");
    const drawn = rendered && markdown?.get(rendered);
    if (drawn) this.words.push({ ...drawn, id });
    return {
      ...(text && {
        text,
        fold: {
          ...outputFold(t),
          ...(all && { press: this.action(all), ...(isOpen(all) && { open: true as const }) }),
        },
      }),
      ...(rendered ? renderedOutput(t) : wrapped(part)),
    };
  }

  /** An opened server call as it came, or a script with what it did (McpCallRows.tsx): each part under its heading. */
  private call(node: Element): void {
    const line = this.rows.filter(({ k }) => k === "line").at(-1)?.id ?? this.from.id;
    const part = node.closest(".cv-cmux-exec__raw") ? "raw" : "call";
    const parts = `${line}:${part}:`;
    for (const child of node.children) {
      if (!child.matches(".cv-mcp-call__part")) {
        this.visit(child);
        continue;
      }
      const id = parts + this.rows.filter((row) => row.id.startsWith(parts)).length;
      const head = words(child.querySelector(".cv-mcp-call__head"));
      const calls = child.querySelector(".cv-cmux-exec__calls");
      const body = child.querySelector(".cv-mcp-call__body");
      const own = { id, k: "result", head, part } as const;
      if (calls) {
        const made = [...calls.children].map(
          (one) => [words(one), words(one.querySelector(".cv-tool__failed"))] as const,
        );
        this.add({ ...own, look: "lines", text: made.map(([said]) => said).join("\n"), ...callsInk(made) });
      } else if (body) {
        const look = body.matches(".cv-cmux-exec__code") ? "code" : "json";
        this.add({ ...own, look, text: body.textContent ?? "", ...(look === "code" && tokensInk(body)) });
      } else this.add({ ...own, ...this.output(child, id) });
    }
  }

  private worked(node: Element): void {
    const label = words(node, `${SKIPPED}, .cv-worked__toggle-sizer`);
    if (!label) return;
    const header = node.matches(".has-divider");
    const id = this.rows.length ? undefined : this.from.id;
    const live = node.matches(".cv-worked--live, .is-below") || this.from.row.turnPhase === "running";
    const pressed = node.matches(".is-toggle[aria-expanded]")
      ? node
      : node.querySelector(".cv-worked__toggle[aria-expanded]");
    const toggle = this.action(pressed);
    const tip = node.hasAttribute("data-retrying") && tipOf(node);
    this.add({
      id,
      k: header ? "head" : "live",
      ...(tip && { tip }),
      ...(live && { state: "running" as const }),
      ...(live ? clockOf(label, id ? this.from.last.get(id)?.clock : undefined, this.from.now) : { label }),
      ...(node.hasAttribute("data-alone") && { alone: true as const }),
      ...(toggle && { toggle }),
      ...(toggle && pressed && isOpen(pressed) && { open: true as const }),
    });
  }

  private error(node: Element): void {
    const details = node.querySelector("details");
    const said = node.querySelector(".cv-turn-error__note");
    const summary = details?.querySelector("summary");
    const buttons = this.buttons(node, "details");
    this.add({
      k: "error",
      label: words(node.querySelector(".cv-turn-error__cause")) || words(node, `${SKIPPED}, button, details`),
      ...(said && { word: words(said) }),
      ...(buttons.length > 0 && { buttons }),
      ...(summary && { toggle: this.action(summary) }),
      ...(details?.open && { open: true as const }),
      ...(details && { text: details.querySelector("[data-error-detail]")?.textContent ?? "" }),
    });
  }

  /** An edited-files card's head; open, a row for each of its files and what follows them. */
  private edited(node: Element): void {
    const pressed = node.querySelector(".acpmux-edited-toggle");
    const open = pressed !== null && isOpen(pressed);
    const outside = words(node.querySelector(".acpmux-edited-outside"));
    const status = words(node.querySelector(".acpmux-edited-undone"));
    const tip = tipOf(node.querySelector(".acpmux-edited-name"));
    const view = words(node.querySelector(".acpmux-edited-hover-label"));
    const sections = open ? [...node.querySelectorAll(".acpmux-edited-section")] : [];
    this.add({
      k: "edit",
      label: words(node.querySelector(".acpmux-edited-name, .acpmux-worklog-headline > span")),
      counts: counts(node.querySelector(".acpmux-edited-head") ?? node),
      ...(tip && { tip }),
      ...(view && { view }),
      ...((outside || status) && { word: [outside, status].filter(Boolean).join(" · ") }),
      ...(pressed && { toggle: this.action(pressed) }),
      ...(open && { open }),
      ...(sections.length > 0 && { more: true as const }),
      buttons: this.buttons(node, ".acpmux-edited-stack, .acpmux-edited-toggle"),
    });
    const files = sections.length ? turnFiles([this.from.row]) : [];
    // They stand in one box right under the card's head (EditedFilesCard.tsx).
    const box = { run: [this.rows.at(-1)!.id] };
    sections.forEach((section, at) => {
      const file = files.find(({ path }) => path === section.getAttribute("data-path"));
      const toggle = section.querySelector(".cv-edit-diff__toggle");
      const changes = section.querySelector(".acpmux-edited-open");
      const note = section.querySelector(".acpmux-edited-status");
      this.add({
        id: `${this.from.id}:file:${section.getAttribute("data-path") ?? at}`,
        k: "diff",
        icon: "diff.file",
        label: words(section.querySelector(".cv-edit-diff__name")),
        counts: counts(section.querySelector(".cv-edit-diff__header") ?? section),
        ...(note && { word: words(note.querySelector("span")) }),
        ...(toggle && { toggle: this.action(toggle) }),
        ...((!toggle || isOpen(toggle)) && { open: true as const }),
        ...(file && filePatch(file, words(section.querySelector(".cv-edit-diff__empty")))),
        ...wrapped(section),
        ...(changes && {
          buttons: [
            { id: this.action(changes)!, label: changes.getAttribute("aria-label") ?? "", icon: "link.external" },
          ],
        }),
        joins: true,
        ...box,
        ...(at < sections.length - 1 && { more: true as const }),
      });
    });
    for (const plain of node.querySelectorAll(".acpmux-edited-plain")) this.note(plain);
  }

  /** "Message to X" and its first line, opening to the words that were sent. */
  private sent(node: Element): void {
    const pressed = node.querySelector("[aria-expanded]");
    const open = pressed !== null && isOpen(pressed);
    const word = words(node.querySelector(".cv-tool__trail"));
    this.add({
      k: "line",
      icon: icon(node.querySelector(".cv-agentmsg__icon")) ?? "message.send",
      label: words(node.querySelector(".cv-agentmsg__sentence"), "svg, [inert], [hidden]"),
      ...(word && node.matches(".is-failed") && { word }),
      ...(node.querySelector(".cv-agentmsg__line.is-live") && { state: "running" as const }),
      ...(pressed && { toggle: this.action(pressed) }),
      ...(open && { open }),
      ...this.face(node, OPENED),
    });
    if (!open) return;
    const of = this.rows.at(-1)!.id;
    this.inside(of, () => {
      const card = node.querySelector(".cv-agentmsg__card");
      if (card && !this.markdown(card, "body")) this.add({ k: "body", text: words(card) });
      // One whose words are nowhere in the chat opens to its call.
      const call = node.querySelector(".cv-sent__call");
      if (call) this.under(call, UNDER_CARD);
      this.details(node, of);
    });
  }

  /** Rows on the card's edge, the first `above` under the box of what is over them. */
  private under(node: Element, above: number): void {
    const first = this.rows.length;
    this.indent = CARD_EDGE;
    for (const child of node.children) this.visit(child);
    this.indent = 0;
    const row = this.rows[first];
    // An opened server call stands 2 lower (conversation.css `.cv-mcp-call`).
    if (row) row.above = above + (node.querySelector(":scope > .cv-mcp-call") ? 2 : 0);
  }

  /** The link under message `of` to how it came, or to the call that sent it, and what that shows once it is open. */
  private details(node: Element, of: string): void {
    const details = node.querySelector(".cv-received__details");
    const link = details?.querySelector(".cv-received__more");
    if (!details || !link) return;
    const open = isOpen(link);
    const call = details.querySelector(".cv-sent__raw-body");
    const text = open && !call ? details.querySelector("pre.cv-tool-output")?.textContent : undefined;
    this.add({
      id: `${of}:details`,
      k: "note",
      look: "details",
      label: words(link) || (link.getAttribute("aria-label") ?? ""),
      toggle: this.action(link),
      ...(open && { open }),
      ...(text && { text }),
      above: UNDER_CARD + 4,
    });
    if (open && call) this.under(call, 0);
  }

  /** Words on the card's edge: where a message was sent from, what came of an answer. */
  private aside(node: Element | null, id: string, above: number): void {
    const label = words(node);
    if (!label) return;
    const failed = node!.matches(".is-failed");
    this.add({
      id,
      k: "note",
      look: "aside",
      label,
      indent: CARD_EDGE,
      above,
      ...(failed && { state: "failed" as const }),
    });
  }

  private received(node: Element): void {
    const pressed = node.querySelector("[aria-expanded]");
    const toggle = this.action(pressed);
    const open = pressed !== null && isOpen(pressed);
    const name = words(node.querySelector(".cv-received__from, .cv-agentmsg__name, .cv-received__sender"));
    const about = tipOf(node.querySelector(".cv-received__mark[title], .cv-received__from[title]"));
    const { message } = this.from.row.incoming?.kind === "message" ? this.from.row.incoming : { message: undefined };
    const opens = node.querySelector<HTMLElement>("button.cv-agent-tag.is-open");
    const sender = opens?.getAttribute("aria-label");
    const session = opens?.dataset.openSession;
    const answers = node.querySelector(".cv-received__reply, .cv-message__reply") !== null;
    this.add({
      k: "received",
      label: name,
      ...(about && { tip: about }),
      ...(open ? {} : { word: node.querySelector(PREVIEW)?.textContent?.trim() ?? "" }),
      icon: icon(node.querySelector(".cv-received__mark, .cv-agentmsg__icon")),
      tone: agentTone(message?.sessionId ?? message?.name ?? name),
      at: this.from.row.at,
      ...(sender && { sender }),
      ...(session && { session }),
      ...(answers && { buttons: [{ id: REPLY, label: this.from.t("message.reply") }] }),
      ...(toggle && { toggle }),
      ...(open && { open }),
      ...this.face(node, OPENED),
    });
    if (!open) return;
    const of = this.rows.at(-1)!.id;
    if (!this.markdown(node, "body")) {
      const text = message?.text ?? words(node.querySelector(".cv-agentmsg__card, .cv-received__text"));
      if (text) this.add({ k: "body", text });
    }
    this.aside(node.querySelector(".cv-user__sent-from"), `${of}:from`, UNDER_CARD);
    this.details(node, of);
    // Its box is as tall as the page says once the editor is laid over the app's rows (laid.ts).
    const reply = node.querySelector(".cv-message__reply");
    if (reply) this.add({ id: replyOf(of), k: "note", editing: { h: 0 }, indent: CARD_EDGE, above: UNDER_CARD + 6 });
    const said = node.querySelector(".cv-message__note");
    this.aside(said, reply ? `${replyOf(of)}:said` : `${of}:replied`, reply ? 4 : UNDER_CARD + 4);
  }

  private footer(node: Element): void {
    const buttons = this.buttons(node);
    this.add({
      k: "footer",
      // One with nothing to show at rest takes no line: its buttons come over the gap under the pointer (conversation.css).
      ...(node.matches(".cv-turn-actions--empty") && { quiet: true as const }),
      ...(buttons.length > 0 && { buttons }),
      ...(node.querySelector(".cv-turn-time") && { at: this.from.row.at }),
      ...(node.matches(".cv-turn-actions--failed") && { alone: true as const }),
      ...(node.querySelector(".cv-turn-stopped") && { word: words(node.querySelector(".cv-turn-stopped")) }),
    });
  }

  /** What stands under a prompt's bubble: why it was not sent, where it is from, and that it waits to be read. Its own row
   * comes too, with what that changes of it. */
  private status(node: Element): void {
    let notes = 0;
    for (const line of node.querySelectorAll(".cv-user__status"))
      if (line.matches(".cv-user__status--failed"))
        this.add({
          id: `${this.from.row.id}:error`,
          k: "error",
          above: STATUS_GAP,
          trailing: true,
          label: words(line.querySelector(".cv-user__failure-text")) || words(line, `${SKIPPED}, button`),
          buttons: this.buttons(line),
        });
      else {
        const press = this.action(line.querySelector("button"));
        const parts = [...line.children].filter((part) => !part.matches("[hidden]"));
        const label = parts.map((part) => words(part)).join(" ") || words(line);
        this.add({ k: "note", ...noteUnder(this.from.row.id, notes++), label, ...(press && { toggle: press }) });
      }
    const now = node.querySelector(".cv-user__send-now");
    const waiting = now ?? node.querySelector(".cv-user__pending-words");
    const row = node.querySelector(".cv-user__queued-hover");
    // They stand where its time does; one that is queued has other buttons.
    if (waiting || row) this.add({ k: "prompt", id: this.from.row.id, ...(row && { buttons: this.buttons(row) }) });
    if (!waiting) return;
    // Its row of buttons is 28 tall, 2 into the gap under the message; the one under pictures alone has room of its own.
    const quiet = !node.matches("[data-steer-pending]") || node.querySelector(".cv-user__bubble") !== null;
    const press = waiting.matches(":disabled") ? undefined : this.action(waiting);
    this.add({
      id: `${this.from.row.id}:waits`,
      k: "note",
      label: words(waiting),
      ...(now && { look: "send" as const }),
      ...(press && { toggle: press }),
      trailing: true,
      ...(quiet ? { quiet, above: 8 } : { above: 6 }),
    });
  }
}

/** The rows `root` draws for `from.row`, in order, and the Markdown they show. */
export function readRow(root: Element, from: Reading): { rows: MetalRow[]; words: Words[] } {
  const reader = new Reader(root, from);
  for (const child of root.children) reader.visit(child);
  return reader;
}
