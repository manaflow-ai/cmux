// The Review inbox (Leo, 2026-12-14: "man ok cmux ought to have a better way to surface and examine
// all these..."): the pull requests that need the person's product decision, one card each, with the
// change in one plain line, the question asked, its checks, why it is held, its video or before/after
// pictures, and Ship, Try, Comment and Not now. The daemon decides every card and runs every action
// (`_acpmux/review/*`); this page draws them in one of three layouts and sends the person's choice.
import { memo, useEffect, useRef, useState, useSyncExternalStore } from "react";
import { Button } from "../../ui/Button";
import { KeyHint } from "../../ui/KeyHint";
import type { Strings } from "../shared/i18n";
import { type ActState, type MediaState, type ReviewSnapshot, type ReviewStore } from "./store";
import { LAYOUTS, type ReviewAction, type ReviewCard, type ReviewLayout, type ReviewMediaRef } from "./types";

type Props = { store: ReviewStore; strings: Strings };

/** The daemon's notes shown in the footer (one per unread PR at most; the first few say enough). */
const MAX_NOTES = 4;

export function ReviewPage({ store, strings }: Props) {
  const snapshot = useSyncExternalStore(store.subscribe, store.getSnapshot);
  const { t } = strings;
  useKeys(store, snapshot);
  if (snapshot.status === "unavailable") return <p className="review-message">{t("review.page.unavailable")}</p>;
  if (snapshot.status === "failed")
    return (
      <p className="review-message" role="alert">
        {snapshot.failure ?? t("review.page.failed")}
      </p>
    );
  if (snapshot.status !== "ready") return <p className="review-message review-muted">{t("review.page.loading")}</p>;
  return (
    <div className={`review review-${snapshot.layout}`}>
      <Header snapshot={snapshot} store={store} strings={strings} />
      {snapshot.cards.length === 0 ? (
        <p className="review-message review-muted">{t("review.page.empty")}</p>
      ) : snapshot.layout === "focus" ? (
        <FocusLayout snapshot={snapshot} store={store} strings={strings} />
      ) : snapshot.layout === "grid" ? (
        <GridLayout snapshot={snapshot} store={store} strings={strings} />
      ) : (
        <ListLayout snapshot={snapshot} store={store} strings={strings} />
      )}
      <Footer snapshot={snapshot} strings={strings} />
    </div>
  );
}

type View = { snapshot: ReviewSnapshot; store: ReviewStore; strings: Strings };

function Header({ snapshot, store, strings }: View) {
  const { t } = strings;
  return (
    <header className="review-header">
      <h1 className="review-title">{t("review.page.title")}</h1>
      <span className="review-muted review-count">
        {strings.format("review.page.count", String(snapshot.cards.length), snapshot.repo, snapshot.base)}
      </span>
      <div className="review-layouts" role="radiogroup" aria-label={t("review.layout.label")}>
        {LAYOUTS.map((layout) => (
          <Button
            key={layout}
            role="radio"
            size="sm"
            variant={snapshot.layout === layout ? "subtle" : "ghost"}
            aria-checked={snapshot.layout === layout}
            onClick={() => store.setLayout(layout)}
          >
            {t(`review.layout.${layout}`)}
          </Button>
        ))}
      </div>
      <Button size="sm" variant="ghost" onClick={() => void store.start()}>
        {t("review.page.refresh")}
      </Button>
    </header>
  );
}

/** (A) The cards as a list on the left, the chosen one whole on the right. */
function ListLayout({ snapshot, store, strings }: View) {
  const card = snapshot.cards.find((c) => c.number === snapshot.selected) ?? snapshot.cards[0];
  return (
    <div className="review-split">
      <ol className="review-list" aria-label={strings.t("review.page.title")}>
        {snapshot.cards.map((c) => (
          <ListRow
            key={c.number}
            card={c}
            active={c.number === card?.number}
            act={snapshot.acts[c.number]}
            strings={strings}
            onSelect={() => store.select(c.number)}
          />
        ))}
      </ol>
      <section className="review-detail">
        {card && <CardBody card={card} snapshot={snapshot} store={store} strings={strings} />}
      </section>
    </div>
  );
}

const ListRow = memo(function ListRow({
  card,
  active,
  act,
  strings,
  onSelect,
}: {
  card: ReviewCard;
  active: boolean;
  act?: ActState;
  strings: Strings;
  onSelect: () => void;
}) {
  const ref = useRef<HTMLLIElement>(null);
  useEffect(() => {
    if (active) ref.current?.scrollIntoView({ block: "nearest" });
  }, [active]);
  return (
    <li ref={ref} className={`review-row${active ? " is-active" : ""}${act?.ok ? " is-done" : ""}`}>
      <Button bare className="review-row-button" aria-current={active} onClick={onSelect}>
        <span className="review-row-line">{card.line}</span>
        <span className="review-row-meta">
          <span className="review-num">#{card.number}</span>
          <ChecksChip card={card} strings={strings} compact />
          {card.held && <span className="review-chip review-chip-held">{strings.t("review.card.held")}</span>}
          {card.media.some((m) => m.kind === "video") && (
            <span className="review-chip">{strings.t("review.card.video")}</span>
          )}
          {act?.ok && <span className="review-chip review-chip-done">{strings.t(`review.done.${act.action}`)}</span>}
        </span>
      </Button>
    </li>
  );
});

/** (B) One big card at a time, its media first: decide, and the next one comes. */
function FocusLayout({ snapshot, store, strings }: View) {
  const at = Math.max(
    0,
    snapshot.cards.findIndex((c) => c.number === snapshot.selected),
  );
  const card = snapshot.cards[at]!;
  return (
    <section className="review-focus">
      <div className="review-focus-progress review-muted">
        <Button
          icon
          size="sm"
          variant="ghost"
          disabled={at === 0}
          onClick={() => store.move(-1)}
          aria-label={strings.t("review.focus.previous")}
        >
          ‹
        </Button>
        <span>{strings.format("review.focus.position", String(at + 1), String(snapshot.cards.length))}</span>
        <Button
          icon
          size="sm"
          variant="ghost"
          disabled={at === snapshot.cards.length - 1}
          onClick={() => store.move(1)}
          aria-label={strings.t("review.focus.next")}
        >
          ›
        </Button>
      </div>
      <CardBody card={card} snapshot={snapshot} store={store} strings={strings} hero />
    </section>
  );
}

/** (C) Media-first tiles; the chosen one opens below the grid. */
function GridLayout({ snapshot, store, strings }: View) {
  const card = snapshot.cards.find((c) => c.number === snapshot.selected);
  return (
    <div className="review-gridwrap">
      <ol className="review-grid">
        {snapshot.cards.map((c) => (
          <Tile
            key={c.number}
            card={c}
            active={c.number === card?.number}
            media={thumbOf(c) ? snapshot.media[thumbOf(c)!.url] : undefined}
            act={snapshot.acts[c.number]}
            store={store}
            strings={strings}
          />
        ))}
      </ol>
      {card && (
        <section className="review-detail review-grid-detail">
          <CardBody card={card} snapshot={snapshot} store={store} strings={strings} />
        </section>
      )}
    </div>
  );
}

/** A tile's picture: its first picture, else its first media (a video shows a placeholder until chosen). */
function thumbOf(card: ReviewCard): ReviewMediaRef | undefined {
  return card.media.find((m) => m.kind === "image") ?? card.media[0];
}

const Tile = memo(function Tile({
  card,
  active,
  media,
  act,
  store,
  strings,
}: {
  card: ReviewCard;
  active: boolean;
  media?: MediaState;
  act?: ActState;
  store: ReviewStore;
  strings: Strings;
}) {
  const ref = useRef<HTMLLIElement>(null);
  const first = thumbOf(card);
  // A tile's first picture is read when the tile scrolls into view (pictures only: a tile's video
  // plays once the tile is chosen).
  useEffect(() => {
    const node = ref.current;
    if (!node || !first || first.kind !== "image") return;
    const seen = new IntersectionObserver((entries) => {
      if (entries.some((e) => e.isIntersecting)) {
        seen.disconnect();
        void store.loadMedia(card, first);
      }
    });
    seen.observe(node);
    return () => seen.disconnect();
  }, [store, card, first]);
  useEffect(() => {
    if (active) ref.current?.scrollIntoView({ block: "nearest" });
  }, [active]);
  const thumb = media;
  return (
    <li ref={ref} className={`review-tile${active ? " is-active" : ""}${act?.ok ? " is-done" : ""}`}>
      <Button bare className="review-tile-button" aria-current={active} onClick={() => store.select(card.number)}>
        <span className="review-tile-media">
          {thumb?.status === "ready" && first?.kind === "image" ? (
            <img src={thumb.src} alt={first.alt} />
          ) : (
            <span className="review-tile-placeholder review-muted">
              {first
                ? strings.t(first.kind === "video" ? "review.card.video" : "review.card.picture")
                : strings.t("review.card.noMedia")}
            </span>
          )}
        </span>
        <span className="review-tile-line">{card.line}</span>
        <span className="review-row-meta">
          <span className="review-num">#{card.number}</span>
          <ChecksChip card={card} strings={strings} compact />
          {card.held && <span className="review-chip review-chip-held">{strings.t("review.card.held")}</span>}
        </span>
      </Button>
    </li>
  );
});

/** One card whole: the line, the question, its state, its media and the four actions. */
function CardBody({ card, snapshot, store, strings, hero = false }: View & { card: ReviewCard; hero?: boolean }) {
  const { t } = strings;
  const act = snapshot.acts[card.number];
  const media = <MediaBlock card={card} states={snapshot.media} strings={strings} />;
  return (
    <article className={`review-card${hero ? " is-hero" : ""}`} aria-label={card.title}>
      {hero && card.media.length > 0 && media}
      <p className="review-line selectable">{card.line}</p>
      <p className="review-decision">{card.decision}</p>
      <div className="review-meta">
        <a className="review-num" href={card.url} target="_blank" rel="noreferrer">
          #{card.number}
        </a>
        <span className="review-chip">{t(`review.kind.${card.kind}`)}</span>
        <ChecksChip card={card} strings={strings} />
        {card.highRisk && <span className="review-chip review-chip-risk">{t("review.card.highRisk")}</span>}
        {card.ios && <span className="review-chip">{t("review.card.ios")}</span>}
        <span className="review-muted">
          {strings.format("review.card.size", String(card.additions), String(card.deletions), String(card.files))}
        </span>
      </div>
      {card.held && (
        <p className="review-held">
          <span className="review-chip review-chip-held">{t("review.card.held")}</span>{" "}
          <span className="selectable">{card.held}</span>
        </p>
      )}
      {card.checks.state === "red" && card.checks.failed.length > 0 && (
        <p className="review-failed selectable">
          {strings.format("review.checks.failedNames", card.checks.failed.join(", "))}
        </p>
      )}
      {card.also.length > 0 && (
        <p className="review-also review-muted">
          {strings.format("review.card.also", card.also.map((n) => `#${n}`).join(" "))}
        </p>
      )}
      <p className="review-title-line review-muted selectable">
        {card.title} · {card.author}
      </p>
      {!hero && card.media.length > 0 && media}
      <Actions card={card} act={act} commenting={snapshot.commenting === card.number} store={store} strings={strings} />
    </article>
  );
}

function ChecksChip({ card, strings, compact = false }: { card: ReviewCard; strings: Strings; compact?: boolean }) {
  const { state, passed, failed, pending } = card.checks;
  const label = compact
    ? strings.t(`review.checks.${state}.short`)
    : strings.format(`review.checks.${state}`, String(passed), String(failed.length), String(pending));
  return <span className={`review-chip review-checks is-${state}`}>{label}</span>;
}

/** Videos first, inline; a picture labeled before beside its after. */
function MediaBlock({
  card,
  states,
  strings,
}: {
  card: ReviewCard;
  states: ReviewSnapshot["media"];
  strings: Strings;
}) {
  const before = card.media.find((m) => m.kind === "image" && m.label === "before");
  const after = card.media.find((m) => m.kind === "image" && m.label === "after");
  const paired = before && after ? [before, after] : [];
  const rest = card.media.filter((m) => !paired.includes(m));
  return (
    <div className="review-media">
      {rest
        .filter((m) => m.kind === "video")
        .map((m) => (
          <MediaItem key={m.url} item={m} state={states[m.url]} strings={strings} />
        ))}
      {paired.length === 2 && (
        <div className="review-pair">
          {paired.map((m) => (
            <figure key={m.url} className="review-figure">
              <figcaption className="review-muted">{strings.t(`review.media.${m.label}`)}</figcaption>
              <MediaItem item={m} state={states[m.url]} strings={strings} />
            </figure>
          ))}
        </div>
      )}
      {rest
        .filter((m) => m.kind === "image")
        .map((m) => (
          <MediaItem key={m.url} item={m} state={states[m.url]} strings={strings} />
        ))}
    </div>
  );
}

function MediaItem({ item, state, strings }: { item: ReviewMediaRef; state?: MediaState; strings: Strings }) {
  if (!state || state.status === "loading") return <div className="review-media-slot review-muted" aria-busy="true" />;
  if (state.status === "failed")
    return (
      <p className="review-media-slot review-muted">
        {strings.t("review.media.failed")}{" "}
        <a href={item.url} target="_blank" rel="noreferrer">
          {strings.t("review.media.open")}
        </a>
      </p>
    );
  if (item.kind === "video")
    return (
      <video
        className="review-video"
        data-review-video
        src={state.src}
        controls
        muted
        loop
        playsInline
        preload="metadata"
        aria-label={item.alt}
      />
    );
  return <img className="review-image" src={state.src} alt={item.alt} />;
}

function Actions({
  card,
  act,
  commenting,
  store,
  strings,
}: {
  card: ReviewCard;
  act?: ActState;
  commenting: boolean;
  store: ReviewStore;
  strings: Strings;
}) {
  const { t } = strings;
  const [text, setText] = useState("");
  const busy = act?.pending === true;
  const run = (action: ReviewAction) => () => void store.act(card.number, action);
  return (
    <div className="review-actions-wrap">
      <div className="review-actions">
        <Button variant="solid" disabled={busy} onClick={run("ship")}>
          {t("review.action.ship")} <KeyHint keys="S" />
        </Button>
        <Button variant="subtle" disabled={busy} onClick={run("try")}>
          {t("review.action.try")} <KeyHint keys="T" />
        </Button>
        <Button variant="subtle" disabled={busy} onClick={() => store.openComment(card.number)}>
          {t("review.action.comment")} <KeyHint keys="C" />
        </Button>
        <Button variant="subtle" disabled={busy} onClick={run("later")}>
          {t("review.action.later")} <KeyHint keys="L" />
        </Button>
      </div>
      {commenting && (
        <form
          className="review-comment"
          onSubmit={(e) => {
            e.preventDefault();
            void store.act(card.number, "comment", text).then(() => setText(""));
          }}
        >
          <textarea
            autoFocus
            className="review-comment-text"
            value={text}
            placeholder={t("review.comment.placeholder")}
            onChange={(e) => setText(e.target.value)}
            onKeyDown={(e) => {
              if (e.key === "Escape") store.closeComment();
              if (e.key === "Enter" && (e.metaKey || e.ctrlKey)) e.currentTarget.form?.requestSubmit();
            }}
          />
          <div className="review-actions">
            <Button type="submit" variant="solid" disabled={busy || !text.trim()}>
              {t("review.comment.send")}
            </Button>
            <Button variant="ghost" onClick={() => store.closeComment()}>
              {t("review.comment.cancel")}
            </Button>
          </div>
        </form>
      )}
      {act && (
        <p
          className={`review-answer selectable${act.pending ? " review-muted" : act.ok ? " is-ok" : " is-refused"}`}
          role="status"
        >
          {act.pending
            ? t(`review.pending.${act.action}`)
            : act.line || t(act.ok ? "review.answer.ok" : "review.answer.refused")}
        </p>
      )}
    </div>
  );
}

function Footer({ snapshot, strings }: { snapshot: ReviewSnapshot; strings: Strings }) {
  const { t } = strings;
  const h = snapshot.hidden;
  const more = [
    h.closed.length ? strings.format("review.footer.closed", String(h.closed.length)) : "",
    h.drafts.length ? strings.format("review.footer.drafts", String(h.drafts.length)) : "",
    h.snoozed.length ? strings.format("review.footer.snoozed", String(h.snoozed.length)) : "",
    h.unrouted.length ? strings.format("review.footer.unrouted", String(h.unrouted.length)) : "",
  ].filter(Boolean);
  return (
    <footer className="review-footer review-muted">
      <span>{strings.format("review.footer.hidden", String(h.fixes.length), String(h.proof.length))}</span>
      {/* visible-only-ok: the hidden numbers of one inbox read (at most the PRs it named). */}
      <span className="selectable">{[...h.fixes, ...h.proof].map((n) => `#${n}`).join(" ")}</span>
      {more.map((line) => (
        <span key={line}>{line}</span>
      ))}
      {snapshot.notes.slice(0, MAX_NOTES).map((note) => (
        <span key={note} className="review-note">
          {note}
        </span>
      ))}
    </footer>
  );
}

/** j/k move, s ship, t try, c comment, l later, space plays the chosen card's video. Never while typing. */
function useKeys(store: ReviewStore, snapshot: ReviewSnapshot) {
  const ready = snapshot.status === "ready";
  useEffect(() => {
    if (!ready) return;
    const onKey = (e: KeyboardEvent) => {
      if (e.metaKey || e.ctrlKey || e.altKey) return;
      const target = e.target as HTMLElement | null;
      if (target && (target.isContentEditable || ["INPUT", "TEXTAREA", "SELECT"].includes(target.tagName))) return;
      const card = store.selectedCard();
      const key = e.key.toLowerCase();
      const run = (action: ReviewAction) => card && void store.act(card.number, action);
      if (key === "j" || e.key === "ArrowDown") store.move(1);
      else if (key === "k" || e.key === "ArrowUp") store.move(-1);
      else if (key === "s") run("ship");
      else if (key === "t") run("try");
      else if (key === "l") run("later");
      else if (key === "c" && card) store.openComment(card.number);
      else if (e.key === " ") {
        const video = document.querySelector<HTMLVideoElement>(".review-card video[data-review-video]");
        if (!video) return;
        if (video.paused) void video.play();
        else video.pause();
      } else return;
      e.preventDefault();
    };
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, [store, ready]);
}

export type { ReviewLayout };
