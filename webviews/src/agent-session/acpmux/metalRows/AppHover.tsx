// The page's hover cards over the app's transcript, in Metal only: the app says which link or chip its pointer is on and where that
// is (asked.ts `{hover}`). The chip's own component stands there, unseen, and hears of the pointer what a browser would tell it, so
// how long its card waits, where it opens, the way to it and what puts it away are the chip's own. The app hears which card is up
// (`pane.metalRows {hovering}`), and then says each move of the pointer, which may be on its way to the card.
import { useContext, useEffect, useLayoutEffect, useMemo, useState, type CSSProperties, type ReactNode } from "react";
import { createPortal, flushSync } from "react-dom";
import { HOVER_INTENT } from "../../../ui/hoverIntent";
import { scrolledOverPage } from "../../../ui/scrollHover";
import {
  UiProvider,
  useOverlayPosition,
  usePopupHost,
  usePortalContainer,
  useUiDirection,
} from "../../../ui/UiProvider";
import { CmuxLinkChip } from "../chips/CmuxLinkChip";
import { WithFacts } from "../chips/FactsHoverCard";
import { UrlChip } from "../chips/LinkChips";
import { cmuxLinkTarget } from "../conversation/cmuxLinks";
import { linkIcon } from "../conversation/inlineMarkdown";
import { linkKind } from "../conversation/markdownModel";
import { ToolVisualPreview } from "../conversation/ToolVisualPreview";
import { postNative } from "../native";
import { useStartedMentions } from "../started/startedSessionCardModel";
import { useSessionHover } from "../started/useSessionHover";
import { SubsessionContext } from "../subagents/subsessions";
import { onMetalHover, type HoverAsk, type HoverPlace } from "./asked";
import type { Capture } from "./drawn";
import { rowClass, spotAt, type Stage } from "./face";
import { useMetalOnly } from "./overTranscript";
import type { Pictures } from "./pictures";
import { SENDER } from "./press";
import type { RowSource } from "./RowSource";
import { METAL_ROWS_OP, type MetalFact } from "./schema";
import "./AppHover.css";

type At = Pick<HoverAsk, "x" | "y">;

/** What a browser says of a mouse after each of a pointer's events: a tooltip hears these (ui/Tooltip.tsx). */
const MOUSE: Partial<Record<string, readonly string[]>> = {
  pointerover: ["mouseover", "mouseenter"],
  pointermove: ["mousemove"],
  pointerout: ["mouseout", "mouseleave"],
};

/** Tells `node` of the app's pointer, whose way on or off it is not from or to anything of the page's. */
function tell(node: Element, type: string, { x, y }: At, to: Element | null = document.body): void {
  const init = { bubbles: true, cancelable: true, clientX: x, clientY: y, relatedTarget: to };
  node.dispatchEvent(new PointerEvent(type, { ...init, pointerType: "mouse" }));
  for (const mouse of MOUSE[type] ?? [])
    node.dispatchEvent(new MouseEvent(mouse, { ...init, bubbles: !/(?:enter|leave)$/.test(mouse) }));
}

const same = (a: HoverPlace, b: HoverPlace) =>
  a.key === b.key && a.press === b.press && a.foot === b.foot && a.from.every((side, at) => side === b.from[at]);

/** The app's pointer among the page's chips and their cards. */
class Pointer {
  /** The chips that stand in the page, and where each one's cards open, by its key. */
  readonly chips = new Map<string, () => Element | null | undefined>();
  readonly cards = new Map<string, HTMLElement>();
  private readonly up = new Set<string>();
  private said: string | undefined;
  private places: readonly HoverPlace[] = [];
  /** What it is on, and what it was on before. */
  private on: string | undefined;
  private last: string | undefined;
  /** The card the pointer went off, onto the app's transcript or out of the pane: which of these, the app says next or never. */
  private off: { card: Element; at: At; wait: ReturnType<typeof setTimeout> } | undefined;

  constructor(private readonly show: (places: readonly HoverPlace[]) => void) {}

  readonly hear = (at: HoverAsk | null): void => {
    if (!at?.still) this.comeOff(at);
    if (!at) {
      scrolledOverPage();
      return this.go(undefined, { x: -1, y: -1 });
    }
    const next = at.on;
    if (next?.key !== this.on) this.go(undefined, at);
    this.place([at.card, next].filter((one) => one !== undefined));
    if (next && next.key !== this.on) this.go(next.key, at);
    if (at.still) return;
    const chip = this.chip(this.on) ?? document.body;
    tell(chip, "pointermove", at);
    if (at.down) tell(chip, "pointerdown", at);
  };

  /** A card of `key` came up, or went. */
  readonly shows = (key: string, up: boolean): void => {
    if (up) this.up.add(key);
    else this.up.delete(key);
    const now = [...this.up].at(-1);
    if (now === this.said) return;
    this.said = now;
    void postNative(METAL_ROWS_OP, { hovering: now ?? false });
  };

  /** The browser's word that the pointer is off a card and on nothing of the page: held until the app may have said it has it. */
  readonly leaves = (event: PointerEvent): void => {
    const card = event.target;
    if (event.relatedTarget !== null || this.off || !(card instanceof Element)) return;
    if (![...this.cards.values()].some((cards) => cards.contains(card))) return;
    event.stopImmediatePropagation();
    const at = { x: event.clientX, y: event.clientY };
    this.off = { card, at, wait: setTimeout(() => this.comeOff(null), HOVER_INTENT.cardGrace) };
  };

  stop(): void {
    clearTimeout(this.off?.wait);
    this.off = undefined;
  }

  private comeOff(at: At | null): void {
    const { off } = this;
    if (!off) return;
    clearTimeout(off.wait);
    tell(off.card, "pointerout", at ?? off.at, at ? document.body : null);
    this.off = undefined;
  }

  private chip(key: string | undefined): Element | undefined {
    return (key && this.chips.get(key)?.()) || undefined;
  }

  /** The pointer goes from the chip it is on to the one of `key`. */
  private go(key: string | undefined, at: At): void {
    const from = this.chip(this.on);
    if (from) tell(from, "pointerout", at);
    if (this.on) this.last = this.on;
    this.on = key;
    const to = this.chip(key);
    if (!to) return;
    // What a chip asks of itself once its chat's name comes in under the pointer (LinkChips.tsx).
    const matches = (selector: string) =>
      selector === ":hover" ? this.on === key : Element.prototype.matches.call(to, selector);
    Object.defineProperty(to, "matches", { configurable: true, value: matches });
    tell(to, "pointerover", at);
  }

  /** Stands `now` where they are, beside the one the pointer was on last and those with a card up. */
  private place(now: readonly HoverPlace[]): void {
    const fresh = new Map(now.map((one) => [one.key, one]));
    const keep = this.places.filter(({ key }) => fresh.has(key) || this.up.has(key) || key === this.last);
    const next = keep.map(({ key }, at) => fresh.get(key) ?? keep[at]!);
    for (const one of fresh.values()) if (!keep.some(({ key }) => key === one.key)) next.push(one);
    if (next.length === this.places.length && next.every((one, at) => same(one, this.places[at]!))) return;
    this.places = next;
    flushSync(() => this.show(next));
  }
}

type HoverProps = {
  source: RowSource;
  stage: Stage;
  pictures: Pictures;
  /** The transcript's own row of `capture`. */
  row: (capture: Capture) => ReactNode;
};

export function AppHover(props: HoverProps) {
  return useMetalOnly() ? <Hovering {...props} /> : null;
}

function Hovering(props: HoverProps) {
  const [places, setPlaces] = useState<readonly HoverPlace[]>([]);
  const [pointer] = useState(() => new Pointer(setPlaces));
  useEffect(() => onMetalHover(pointer.hear), [pointer]);
  useEffect(() => {
    // Before any card hears of it (chips/useHoverCard.ts `watchCardEnd`).
    window.addEventListener("pointerout", pointer.leaves, true);
    return () => {
      window.removeEventListener("pointerout", pointer.leaves, true);
      pointer.stop();
    };
  }, [pointer]);
  return places.map((place) => <Chip key={place.key} place={place} pointer={pointer} {...props} />);
}

type ChipProps = HoverProps & { place: HoverPlace; pointer: Pointer };

function Chip({ place, pointer, source, stage, pictures, row }: ChipProps) {
  const { id, key, press, from, foot } = place;
  const page = usePortalContainer() ?? document.body;
  const ui = { dir: useUiDirection(), overlayPosition: useOverlayPosition(), popupHost: usePopupHost() };
  const [cards, setCards] = useState<HTMLElement | null>(null);
  useLayoutEffect(() => {
    if (!cards) return;
    pointer.cards.set(key, cards);
    const look = () => pointer.shows(key, cards.querySelector(".ui-tooltip") !== null);
    const changes = new MutationObserver(look);
    changes.observe(cards, { childList: true, subtree: true });
    return () => {
      changes.disconnect();
      pointer.cards.delete(key);
      pointer.shows(key, false);
    };
  }, [cards, key, pointer]);
  const chip = useMemo(
    () => (node: HTMLElement | null) =>
      void (node ? pointer.chips.set(key, () => node.querySelector(".cv-tool-visual, a, button")) : pointer.chips.delete(key)),
    [key, pointer],
  );
  const spot = spotAt(press);
  const [x, y, width, height] = from;
  const box = { left: x, top: y, width, height: Math.max(foot - y, height), "--metal-hover-height": `${height}px` };
  const layer = <div ref={setCards} />;
  if (spot !== undefined)
    return (
      <>
        <UiProvider container={cards} {...ui}>
          <Standing {...{ place, pointer, source, stage, pictures, row, spot }} />
        </UiProvider>
        {createPortal(layer, page)}
      </>
    );
  return createPortal(
    <>
      {/* The paragraph it is in, from there on down: which side of it a chat's card takes (`hoverCardSide`). */}
      <p ref={chip} className="metal-hover" aria-hidden="true" style={box as CSSProperties}>
        <UiProvider container={cards} {...ui}>
          <Named id={id} press={press} source={source} pictures={pictures} />
        </UiProvider>
      </p>
      {layer}
    </>,
    page,
  );
}

/** The row that `place` is in, by its own component: it stands, unseen, where the app has it, so what is under the pointer is what
 * the page would have there. */
function Standing({ place, pointer, source, stage, row, spot }: ChipProps & { spot: number }) {
  const { id, key, from } = place;
  const [node, setNode] = useState<HTMLElement | null>(null);
  const drawn = source.drawn(id);
  const capture = drawn && source.captureOf(drawn);
  const at = drawn?.face && stage.spots(drawn.face)[spot]?.at;
  useLayoutEffect(() => {
    const own = () => (at === undefined ? undefined : node?.querySelectorAll("*")[at]);
    pointer.chips.set(key, own);
    const box = own()?.getClientRects()[0];
    if (node && box) {
      const [, dx = "0", dy = "0"] = /^(-?[\d.]+)px(?: (-?[\d.]+)px)?$/.exec(node.style.translate) ?? [];
      node.style.translate = `${from[0] - box.x + Number(dx)}px ${from[1] - box.y + Number(dy)}px`;
    }
    return () => void pointer.chips.delete(key);
  });
  if (!capture || !stage.at) return null;
  return createPortal(
    <article ref={setNode} className={rowClass(capture.row)} style={{ visibility: "hidden" }}>
      {row(capture)}
    </article>,
    stage.at,
  );
}

/** What `press` names, as the transcript's own component of it. */
function Named({ id, press, source, pictures }: Pick<HoverProps, "source" | "pictures"> & { id: string; press: string }) {
  const subsessions = useContext(SubsessionContext);
  const { mentions } = useStartedMentions();
  const open = subsessions?.openSender ?? subsessions?.open;
  if (press === SENDER) return <Chat session={source.drawn(id)?.session} open={open} />;
  const [, kind, rest = ""] = /^(\w+):([\s\S]*)$/.exec(press) ?? [];
  if (kind === "session") {
    // A chat this one started opens as its card does by itself (started/StartedSessionCard.tsx).
    const started = mentions.some(({ sessionId }) => sessionId === rest);
    return <Chat session={rest} open={started ? undefined : open} />;
  }
  if (kind === "facts") return <Fact fact={source.drawn(id)?.facts?.[Number(rest)]} />;
  if (kind === "pic" || kind === "picture") {
    const src = kind === "pic" ? pictures.bytes(rest) : rest;
    return src ? <ToolVisualPreview source={src} label={source.drawn(id)?.pictures?.[0]?.alt ?? ""} /> : null;
  }
  return kind === "link" ? <Link href={rest} /> : null;
}

function Fact({ fact }: { fact: MetalFact | undefined }) {
  return <WithFacts facts={[fact]}>{(trigger) => <button type="button" tabIndex={-1} {...trigger} />}</WithFacts>;
}

function Chat({ session = "", open }: { session?: string; open?: (session: string) => void }) {
  const { trigger, card } = useSessionHover(session, open);
  return (
    <>
      <button type="button" tabIndex={-1} {...trigger} />
      {card}
    </>
  );
}

/** As a reply's (conversation/inlineMarkdown.tsx). */
function Link({ href }: { href: string }) {
  const web = /^https?:\/\//i.test(href);
  const link = web ? (
    <UrlChip href={href} icon={linkKind(href) === "web" ? undefined : linkIcon(href)}>
      {href}
    </UrlChip>
  ) : null;
  const names = cmuxLinkTarget(href) !== undefined && (!web || href.includes("/deeplink/"));
  return names ? <CmuxLinkChip href={href} fallback={link} /> : link;
}
