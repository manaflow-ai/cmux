// What an agent CLI update brings, on its offer (the model picker's update row, the quick model
// menu's What's New): the pending versions' changelog from acpmux (`_acpmux/harness/changelog`),
// newest first, one header per version and its bullet items. `compact` is the hover preview: the
// newest few versions and items, then how many more. The full card lists every pending version
// and links the harness's whole changelog. A harness acpmux knows no changelog for draws nothing.
import { type ReactNode, useEffect, useState } from "react";
import type { Changelog } from "./harnessUpdates";
import { useT } from "./i18n";
import { safeHref } from "./replyHref";
import { callChipHost } from "./chips/host";

const COMPACT_VERSIONS = 3;
const COMPACT_ITEMS = 4;

/// An offer's changelog, read when `wanted` turns true (a hover or a click), then kept.
export function useChangelog(load: (() => Promise<Changelog>) | undefined, wanted: boolean) {
  const [state, setState] = useState<{ changelog?: Changelog; failed?: boolean }>({});
  const [asked, setAsked] = useState(false);
  if (wanted && !asked && load) setAsked(true);
  useEffect(() => {
    if (!asked || !load) return;
    let live = true;
    load().then(
      (changelog) => live && setState({ changelog }),
      () => live && setState({ failed: true }),
    );
    return () => {
      live = false;
    };
  }, [asked, load]);
  return { ...state, loading: asked && !state.changelog && !state.failed };
}

/// A changelog item's markdown, drawn as text: `code` spans kept, emphasis and link syntax dropped
/// (a link's text stays; the card's own link opens the changelog).
export function itemText(markdown: string): ReactNode[] {
  const plain = markdown
    .replace(/\[([^\]]+)\]\([^)]*\)/g, "$1")
    .replace(/\*\*([^*]+)\*\*/g, "$1")
    .replace(/__([^_]+)__/g, "$1");
  return plain.split(/(`[^`]+`)/g).map((part, index) =>
    part.length > 2 && part.startsWith("`") && part.endsWith("`") ? (
      <code key={index} className="acpmux-changelog-code">
        {part.slice(1, -1)}
      </code>
    ) : (
      part
    ),
  );
}

export function ChangelogCard({ changelog, compact = false }: { changelog: Changelog; compact?: boolean }) {
  const t = useT();
  const entries = compact ? changelog.entries.slice(0, COMPACT_VERSIONS) : changelog.entries;
  const moreVersions = changelog.entries.length - entries.length;
  const source = changelog.source ? safeHref(changelog.source) : undefined;
  if (changelog.entries.length === 0) return null;
  return (
    <div className="acpmux-changelog flex flex-col gap-2 text-detail text-fg" data-compact={compact || undefined}>
      {entries.map((entry) => {
        const items = compact ? entry.items.slice(0, COMPACT_ITEMS) : entry.items;
        const moreItems = entry.items.length - items.length;
        return (
          <section key={entry.version} className="acpmux-changelog-entry flex flex-col gap-1">
            <h3 className="acpmux-changelog-version m-0 flex items-baseline gap-2 text-detail font-semibold text-fg">
              {entry.version}
              {entry.date && <span className="font-normal text-muted">{entry.date}</span>}
            </h3>
            {items.length > 0 ? (
              <ul className="acpmux-changelog-items m-0 flex list-disc flex-col gap-0.5 pl-4">
                {items.map((item, index) => (
                  <li key={index} className="text-muted">
                    {itemText(item)}
                  </li>
                ))}
              </ul>
            ) : (
              <p className="m-0 text-muted">{t("changelog.noItems")}</p>
            )}
            {moreItems > 0 && <p className="m-0 pl-4 text-muted">{t("changelog.moreItems", { n: moreItems })}</p>}
          </section>
        );
      })}
      {moreVersions > 0 && <p className="m-0 text-muted">{t("changelog.moreVersions", { n: moreVersions })}</p>}
      {!compact && source && (
        <button
          type="button"
          className="acpmux-changelog-link cursor-pointer self-start border-0 bg-transparent p-0 font-[inherit] text-detail text-fg underline"
          onClick={() => void callChipHost("browser.open", { url: source })}
        >
          {t("changelog.full")}
        </button>
      )}
    </div>
  );
}
