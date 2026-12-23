// The page's own cards (cards.ts) in Metal only, each over the room the app keeps for it in its rows, with its own mouse, selection
// and scrolling: once its transcript stands still the app says where they are, and leaves a room to the page when the card is painted
// there (cardsPainted.ts). While it moves, its view is shut over them and they stay as they are.
//
// The layer is a scroller with room both ways, and what it shows does not scroll with it. So a wheel over a card, or over its frame,
// whose page is of another origin and tells this one of no wheel, scrolls the layer by what the card has no use for, and the app's
// transcript is moved by that. Its scroll is taken back as the transcript comes to rest, not before: WebKit drops the rest of a
// gesture whose scroller is moved.
import {
  useEffect,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
  useSyncExternalStore,
  type ReactNode,
  type UIEvent,
} from "react";
import { HOST_GLASS_INERT_ATTRIBUTE } from "../../../ui/glass/hostGlass";
import { MessageScopeContext } from "../chips/messageScope";
import { ReplyFoldersContext } from "../chips/replyFolders";
import { ReferenceScopeContext } from "../conversation/bareReferences";
import { MarkdownBlock } from "../conversation/Markdown";
import { RenderToolCard } from "../conversation/RenderCard";
import { CardCopy } from "../useNearViewport";
import { roomIn, watchRoom, type Room } from "./appRoom";
import { onMetalLive, type CardsAt, type EditingAt } from "./asked";
import type { Cards, NearCard, PageCard } from "./cards";
import { CardsPainted } from "./cardsPainted";
import { watchPageColors } from "./colors";
import { moveApp } from "./moveApp";
import { useMetalOnly } from "./overTranscript";
import "./AppCards.css";

/** How far the layer scrolls each way from where it rests, in px. */
const REST = 100_000;

export function AppCards({ cards }: { cards: Cards }) {
  return useMetalOnly() ? <Layer cards={cards} /> : null;
}

function Layer({ cards }: { cards: Cards }) {
  const shown = useSyncExternalStore(cards.subscribe, cards.now);
  const [said, setSaid] = useState<CardsAt>();
  const [room, setRoom] = useState<Room>();
  const [painted] = useState(() => new CardsPainted((id, h) => cards.measured(id, h)));
  const layer = useRef<HTMLDivElement>(null);
  useEffect(() => {
    const look = () => setRoom(roomIn(layer.current!));
    const quiet = onMetalLive((next) => {
      cards.come(next.at.map(({ id }) => id));
      setSaid(next);
      look();
    });
    const still = watchRoom(look);
    return () => {
      quiet();
      still();
    };
  }, [cards]);
  useEffect(() => watchPageColors(document, () => painted.changed()), [painted]);
  useEffect(() => {
    if (said)
      painted.stand(
        said.n,
        said.at.map(({ id }) => id),
      );
  }, [painted, said]);
  const places = useMemo(() => new Map(said?.at.map((at) => [at.id, at])), [said]);
  return (
    <div ref={layer} className="metal-cards" {...{ [HOST_GLASS_INERT_ATTRIBUTE]: "" }}>
      {room && shown.length > 0 && (
        <Scroller height={room.to - room.from} top={room.from - room.top} cut={cutTo(shown, places, room)} rests={said}>
          <CardCopy.Provider value="here">
            {shown.map(({ card, h }) => (
              <Card key={card.id} card={card} at={places.get(card.id)} tall={h} room={room} painted={painted} />
            ))}
          </CardCopy.Provider>
        </Scroller>
      )}
    </div>
  );
}

/** How far the ground a card stands on goes past it, in px. */
const EDGE = 1;

/** What there is of the layer: the cards `shown`, where they stand. */
function cutTo(shown: readonly NearCard[], places: ReadonlyMap<string, EditingAt>, { left, from }: Room): string {
  const cards = shown.map(({ card, h }) => {
    const at = places.get(card.id);
    const width = (at?.w ?? 0) + 2 * EDGE;
    return at ? `M${at.x - left - EDGE} ${at.y - from - EDGE}h${width}v${h + 2 * EDGE}h${-width}z` : "";
  });
  return `path("${cards.join("") || "M0 0"}")`;
}

/// `cut`: what of it is there. `rests`: another object each time the app's transcript has come to rest.
function Scroller({
  height,
  top,
  cut,
  rests,
  children,
}: {
  height: number;
  top: number;
  cut: string;
  rests: unknown;
  children: ReactNode;
}) {
  const scroll = useRef<HTMLDivElement>(null);
  const was = useRef(0);
  useLayoutEffect(() => {
    scroll.current!.scrollTop = REST;
    was.current = scroll.current!.scrollTop;
  }, [rests]);
  const onScroll = ({ currentTarget: { scrollTop } }: UIEvent) => {
    const by = scrollTop - was.current;
    was.current = scrollTop;
    if (by) moveApp({ by });
  };
  return (
    <div ref={scroll} className="metal-cards__scroll" style={{ top, height, clipPath: cut }} onScroll={onScroll}>
      <div style={{ height: height + 2 * REST }}>
        <div className="metal-cards__stage" style={{ height }}>
          {children}
        </div>
      </div>
    </div>
  );
}

type CardProps = { card: PageCard; at: EditingAt | undefined; tall: number; room: Room; painted: CardsPainted };

function Card({ card: { id, place, of }, at, tall, room, painted }: CardProps) {
  const [watch] = useState(() => (node: HTMLDivElement | null) => (node ? painted.watch(id, node) : undefined));
  const seen = at !== undefined && at.y + tall > room.from && at.y < room.to;
  return (
    <div
      className="metal-card"
      // Nothing in one that is out of the transcript's view takes the keyboard: the layer would scroll to it.
      inert={!seen}
      data-menu-row={of.row}
      style={
        at ? { left: at.x - room.left - EDGE, top: at.y - room.from - EDGE, width: at.w } : { visibility: "hidden" }
      }
    >
      <div ref={watch} className={`metal-card__own${"tool" in of ? "" : " cv-md cv-reply selectable"}`}>
        {"tool" in of ? <RenderToolCard tool={of.tool} /> : <Block {...of} place={of.place} at={place} />}
      </div>
    </div>
  );
}

/// A block as it is in its reply (Markdown.tsx), `at` its place there.
function Block({
  block,
  opts,
  folders,
  place,
  at,
}: Omit<Exclude<PageCard["of"], { tool: unknown }>, "row"> & { at: string }) {
  const { scope, message, host } = place;
  const from = useMemo(() => (message ? { host } : null), [message, host]);
  const end = at.lastIndexOf("|");
  return (
    <MessageScopeContext.Provider value={from}>
      <ReferenceScopeContext.Provider value={scope}>
        <ReplyFoldersContext.Provider value={folders}>
          <MarkdownBlock
            block={block}
            opts={opts}
            depth={0}
            artifactIdentity={`${at.slice(0, end)}\u0000${at.slice(end + 1)}`}
          />
        </ReplyFoldersContext.Provider>
      </ReferenceScopeContext.Provider>
    </MessageScopeContext.Provider>
  );
}
