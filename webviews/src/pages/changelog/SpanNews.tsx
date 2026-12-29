// "What's new since your last update" as happy news (Leo 2026-10-21: "make it read like happy
// news"): the top two or three changes lead, each with its picture or clip playing in place; the
// rest of New and Improved follow as cards in a grid; Fixed folds into one line. Security keeps
// its list, open: it is the one group a person must not miss.
//
// Every change with a clip shows it at the clip's own shape, uncut, with its caption: what you can
// now do (Leo 2026-10-24: "it's like you're not even showing anything properly off"). A clip is the
// feature in use, cropped to where it happens (scripts/cmux-next/media/whats-new-clips.py), so it is
// never boxed and cropped again here. `ctx.news` picks how they sit (NewsLayout); "lead" is the row
// of three the clips replaced.
import type { ReleaseItem, ReleaseView } from "./model";
import { categoryLabel, Groups, ItemActions, Media, RowActions, type PartsContext } from "./ReleaseParts";
import { ChangePullRequest } from "./ChangePullRequest";

/** At most this many changes lead the section. */
const LEAD_MAX = 3;
/** A lead without a picture only fills the row up to this many. */
const LEAD_MIN = 2;
const PARAGRAPH_BREAK_RE = /\n{2,}/;
const DATA_WEBP_RE = /^data:image\/webp[;,]/;
const WEBP_EXT_RE = /\.webp$/i;
const EMPTY_ITEMS: readonly ReleaseItem[] = Object.freeze([]);

function leadItemsFrom(hero: ReleaseItem | undefined, news: readonly ReleaseItem[]): ReleaseItem[] {
  const lead: ReleaseItem[] = hero ? [hero] : [];
  for (let i = 0; i < news.length && lead.length < LEAD_MAX; i += 1) {
    const item = news[i]!;
    if (item.media && !lead.includes(item)) lead.push(item);
  }
  for (let i = 0; i < news.length && lead.length < LEAD_MIN; i += 1) {
    const item = news[i]!;
    if (item.category === "new" && !lead.includes(item)) lead.push(item);
  }
  return lead;
}

/** The changes that lead: the view's hero, the other New and Improved changes with a picture,
    then New ones while fewer than LEAD_MIN lead. */
export function leadItems(view: ReleaseView): ReleaseItem[] {
  return leadItemsFrom(view.hero, newsItems(view));
}

function newsItems(view: ReleaseView): ReleaseItem[] {
  const out: ReleaseItem[] = [];
  for (let i = 0; i < view.groups.length; i += 1) {
    const group = view.groups[i]!;
    if (group.category !== "new" && group.category !== "improved") continue;
    for (let j = 0; j < group.items.length; j += 1) out.push(group.items[j]!);
  }
  return out;
}

/** What the clip shows you can now do: its caption (the clip's alt, release-notes.py), else the
    change's first paragraph. */
function clipCaption(item: ReleaseItem): string {
  const alt = item.media?.alt?.trim();
  return alt && alt !== item.title ? alt : firstParagraph(item.summary);
}

function firstParagraph(text: string): string {
  const br = text.search(PARAGRAPH_BREAK_RE);
  return br === -1 ? text : text.slice(0, br);
}

/** A recorded clip (whats-new-clips.py makes only animated WebP) or a video, not a pull
    request's screenshot (PNG, JPEG or GIF). The app inlines both as data: URLs and calls both
    "image", so the format is what tells them apart. */
export function isClip(item: ReleaseItem): boolean {
  const src = item.media?.light ?? "";
  return !!item.media?.video || DATA_WEBP_RE.test(src) || WEBP_EXT_RE.test(src);
}

function clipItemsFrom(
  hero: ReleaseItem | undefined,
  news: readonly ReleaseItem[],
  fixes: readonly ReleaseItem[],
): ReleaseItem[] {
  const seen = new Set<ReleaseItem>();
  const out: ReleaseItem[] = [];
  const consider = (item: ReleaseItem) => {
    if (!seen.has(item) && isClip(item)) {
      seen.add(item);
      out.push(item);
    }
  };
  if (hero) consider(hero);
  for (let i = 0; i < news.length; i += 1) consider(news[i]!);
  for (let i = 0; i < fixes.length; i += 1) consider(fixes[i]!);
  return out;
}

/** The changes that show a clip: the hero first, then New, Improved and Fixed in order (a fix
    with a clip shows it working; Security keeps its own list). */
export function clipItems(view: ReleaseView): ReleaseItem[] {
  let fixes: readonly ReleaseItem[] = EMPTY_ITEMS;
  const news: ReleaseItem[] = [];
  for (let i = 0; i < view.groups.length; i += 1) {
    const group = view.groups[i]!;
    if (group.category === "new" || group.category === "improved") {
      for (let j = 0; j < group.items.length; j += 1) news.push(group.items[j]!);
    } else if (group.category === "fixed" && fixes === EMPTY_ITEMS) {
      fixes = group.items;
    }
  }
  return clipItemsFrom(view.hero, news, fixes);
}

export function SpanNews({ view, ctx }: { view: ReleaseView; ctx: PartsContext }) {
  const layout = ctx.news ?? "grid";
  const news: ReleaseItem[] = [];
  const security: ReleaseView["groups"][number][] = [];
  let fixedItems: readonly ReleaseItem[] = EMPTY_ITEMS;
  for (let i = 0; i < view.groups.length; i += 1) {
    const group = view.groups[i]!;
    if (group.category === "new" || group.category === "improved") {
      for (let j = 0; j < group.items.length; j += 1) news.push(group.items[j]!);
    } else if (group.category === "security") {
      security.push(group);
    } else if (group.category === "fixed" && fixedItems === EMPTY_ITEMS) {
      fixedItems = group.items;
    }
  }
  const clips = layout === "lead" ? [] : clipItemsFrom(view.hero, news, fixedItems);
  const clipSet = clips.length > 0 ? new Set(clips) : undefined;
  // Without clips (or in the old layout) the lead row stays as it was; beside clips, only a hero
  // with none leads, in words.
  const lead =
    clips.length === 0 ? leadItemsFrom(view.hero, news) : view.hero && !clipSet!.has(view.hero) ? [view.hero] : [];
  const leadSet = lead.length > 0 ? new Set(lead) : undefined;
  const cards: ReleaseItem[] = [];
  for (let i = 0; i < news.length; i += 1) {
    const item = news[i]!;
    if (!leadSet?.has(item) && !clipSet?.has(item)) cards.push(item);
  }
  const fixed: ReleaseItem[] = [];
  for (let i = 0; i < fixedItems.length; i += 1) {
    const item = fixedItems[i]!;
    if (!clipSet?.has(item)) fixed.push(item);
  }
  // When fixes are all the update's news, their list is open: one closed line would hide all of it.
  const onlyFixes = clips.length === 0 && lead.length === 0 && cards.length === 0 && security.length === 0;
  return (
    <>
      {clips.length > 0 && (
        <div className={`cln-clips cln-clips-${layout}`}>
          {clips.map((item, index) => (
            <article key={`${item.id}-${index}`} className="cln-clip">
              <Media media={item.media!} className="cln-clip-media" strings={ctx.strings} />
              <div className="cln-clip-text">
                <span className="cln-card-kind">{categoryLabel(ctx.strings, item.category)}</span>
                <h2 className="cln-clip-title">
                  {item.pr ? <ChangePullRequest pr={item.pr} title={item.title} /> : item.title}
                </h2>
                <p className="cln-clip-caption">{clipCaption(item)}</p>
                <ItemActions item={item} ctx={ctx} />
              </div>
            </article>
          ))}
        </div>
      )}
      {lead.length > 0 && (
        <div className="cln-lead-row" data-count={lead.length}>
          {lead.map((item, index) => (
            <article key={`${item.id}-${index}`} className="cln-lead">
              {item.media && <Media media={item.media} className="cln-lead-media" strings={ctx.strings} />}
              <h2 className="cln-lead-title">
                {item.pr ? <ChangePullRequest pr={item.pr} title={item.title} /> : item.title}
              </h2>
              {item.summary && <p className="cln-lead-summary">{firstParagraph(item.summary)}</p>}
              <ItemActions item={item} ctx={ctx} />
            </article>
          ))}
        </div>
      )}
      {cards.length > 0 && (
        <ul className="cln-cards">
          {cards.map((item, index) => (
            <li key={`${item.id}-${index}`} className="cln-card">
              <span className="cln-card-kind">{categoryLabel(ctx.strings, item.category)}</span>
              <h3 className="cln-card-title">
                {item.pr ? <ChangePullRequest pr={item.pr} title={item.title} /> : item.title}
              </h3>
              {item.summary && <p className="cln-card-summary">{firstParagraph(item.summary)}</p>}
              {item.media && <Media media={item.media} className="cln-card-media" strings={ctx.strings} />}
              <RowActions item={item} ctx={ctx} />
            </li>
          ))}
        </ul>
      )}
      {security.length > 0 && <Groups view={{ ...view, groups: security }} ctx={ctx} />}
      {fixed.length > 0 && (
        <details className="cln-fixed" open={onlyFixes}>
          <summary>
            {categoryLabel(ctx.strings, "fixed")}
            <span className="cl-count">{fixed.length}</span>
          </summary>
          <ul>
            {fixed.map((item, index) => (
              <li key={`${item.id}-${index}`}>
                <span className="cl-row-text">
                  {item.pr ? (
                    <ChangePullRequest pr={item.pr} title={item.title} />
                  ) : (
                    <span className="cl-row-title">{item.title}</span>
                  )}
                  {item.summary && <span className="cl-row-summary"> {firstParagraph(item.summary)}</span>}
                </span>
                <RowActions item={item} ctx={ctx} />
              </li>
            ))}
          </ul>
        </details>
      )}
    </>
  );
}
