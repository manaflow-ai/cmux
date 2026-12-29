// The Chief view gallery beside the Chief: a switcher of dots (one per view that is on, like New
// Tab's), the gallery of every view (CHIEF_VIEWS) with its description, an on/off switch and where
// to open it, and the views themselves: one in the pane, and optionally a second beside it as a
// split (half) or a sidebar (a narrow column). Below NARROW of the page's own width the second
// view stacks under the first.
import { useEffect, useMemo, useSyncExternalStore } from "react";
import { Button } from "../../ui/Button";
import { useDeadlineNow } from "../../ui/pageClock";
import { SplitEdge } from "../../ui/SplitEdge";
import { Switch } from "../../ui/Switch";
import type { Strings } from "../shared/i18n";
import { nextDay, startOfDay } from "./model";
import { FixedNow, ViewGlyph } from "./parts";
import { CHIEF_VIEWS, viewById, type ChiefViewManifest } from "./registry";
import type { ChiefViewsStore, ViewNeed } from "./store";
import type { Placement } from "./types";

const PLACEMENTS: Placement[] = ["pane", "split", "sidebar"];

export function ChiefViewsPage({
  store,
  strings,
  now: fixedNow,
}: {
  store: ChiefViewsStore;
  strings: Strings;
  /** A fixed clock (the gallery); else each "4 min" stamp keeps its own and the page only the day. */
  now?: number;
}) {
  const data = useSyncExternalStore(store.subscribe, store.getSnapshot);
  const today = startOfDay(useDeadlineNow(nextDay, fixedNow));
  const { layout } = data;
  const main = viewById(layout.main);
  const side = layout.side ? viewById(layout.side.id) : undefined;
  const needs = useMemo(() => {
    const out: ViewNeed[] = [];
    const seen = new Set<ViewNeed>();
    if (main) {
      for (let i = 0; i < main.needs.length; i += 1) {
        const need = main.needs[i]!;
        if (!seen.has(need)) {
          seen.add(need);
          out.push(need);
        }
      }
    }
    if (side) {
      for (let i = 0; i < side.needs.length; i += 1) {
        const need = side.needs[i]!;
        if (!seen.has(need)) {
          seen.add(need);
          out.push(need);
        }
      }
    }
    return out;
  }, [main, side]);
  const needKey = needs.join(",");
  useEffect(() => {
    store.need(needKey ? (needKey.split(",") as ViewNeed[]) : []);
  }, [store, needKey]);
  const { t } = strings;
  const enabled = useMemo(() => {
    const enabledSet = new Set(layout.enabled);
    const out: (typeof CHIEF_VIEWS)[number][] = [];
    for (let i = 0; i < CHIEF_VIEWS.length; i += 1) {
      const view = CHIEF_VIEWS[i]!;
      if (enabledSet.has(view.id)) out.push(view);
    }
    return out;
  }, [layout.enabled]);
  // One set of callbacks for the store's life: the rows' memo compares them.
  const actions = useMemo(
    () => ({
      onOpenAgent: store.open.bind(store),
      onOpenURL: store.openURL.bind(store),
      onSetFleetURL: store.setFleetURL.bind(store),
    }),
    [store],
  );
  const props = { data, strings, today, ...actions };
  return (
    <FixedNow.Provider value={fixedNow}>
      <div className="cv-page" data-catalog={data.catalog ? "" : undefined}>
        <header className="cv-header">
          {enabled.length > 0 && (
            <nav className="cv-dots" aria-label={t("chiefViews.page.title")}>
              {enabled.map((view) => (
                <button
                  key={view.id}
                  type="button"
                  className="cv-dot"
                  data-view={view.id}
                  aria-current={view.id === layout.main ? "page" : undefined}
                  aria-label={t(view.title)}
                  title={t(view.title)}
                  onClick={() => store.show(view.id, "pane")}
                >
                  <ViewGlyph glyph={view.glyph} size={14} />
                </button>
              ))}
            </nav>
          )}
          <div className="cv-heading">
            <h1 className="cv-title">{main ? t(main.title) : t("chiefViews.page.title")}</h1>
            {main && <p className="cv-description">{t(main.description)}</p>}
          </div>
          <div className="cv-actions">
            {needs.some((need) => need !== "agents") && (
              <Button size="sm" className="cv-button" onClick={() => store.refresh(needs)}>
                {t("chiefViews.refresh")}
              </Button>
            )}
            <Button
              size="sm"
              className="cv-button"
              aria-expanded={data.catalog}
              aria-controls="cv-gallery"
              onClick={() => store.setCatalog(!data.catalog)}
            >
              {t("chiefViews.gallery.button")}
            </Button>
          </div>
        </header>
        {data.catalog && <Gallery store={store} strings={strings} enabled={layout.enabled} main={layout.main} />}
        {data.offline && <p className="cv-note cv-offline">{t("chiefViews.offline")}</p>}
        {main ? (
          <div className="cv-layout" data-side={layout.side?.placement}>
            <section className="cv-pane" data-view={main.id} aria-label={t(main.title)}>
              <main.component {...props} placement="pane" />
            </section>
            {side && layout.side && (
              <section
                className="cv-side"
                data-view={side.id}
                data-placement={layout.side.placement}
                aria-label={t(side.title)}
              >
                <div className="cv-side-head">
                  <ViewGlyph glyph={side.glyph} size={12} />
                  <h2 className="cv-side-title">{t(side.title)}</h2>
                  <button type="button" className="cv-link" onClick={() => store.show(side.id, "pane")}>
                    {t("chiefViews.placement.pane")}
                  </button>
                  <button type="button" className="cv-link" onClick={() => store.closeSide()}>
                    {t("chiefViews.side.close")}
                  </button>
                </div>
                <side.component {...props} placement={layout.side.placement} />
                {/* Its line is the split's divider and drags as one (ui/SplitEdge.tsx); each placement
                  keeps its own width. */}
                <SplitEdge
                  side="start"
                  property="--chief-views-side-width"
                  storageKey={`cmux.chiefViews.side.${layout.side.placement}.width`}
                  min={200}
                  max={layout.side.placement === "split" ? 1200 : 480}
                  on="parent"
                />
              </section>
            )}
          </div>
        ) : (
          !data.catalog && <p className="cv-note">{t("chiefViews.empty")}</p>
        )}
      </div>
    </FixedNow.Provider>
  );
}

function Gallery({
  store,
  strings,
  enabled,
  main,
}: {
  store: ChiefViewsStore;
  strings: Strings;
  enabled: readonly string[];
  main?: string;
}) {
  const { t } = strings;
  const enabledSet = enabled.length > 0 ? new Set(enabled) : undefined;
  return (
    <section id="cv-gallery" className="cv-gallery" aria-label={t("chiefViews.gallery.title")}>
      <div className="cv-gallery-head">
        <h2 className="cv-gallery-title">{t("chiefViews.gallery.title")}</h2>
        <p className="cv-description">{t("chiefViews.gallery.subtitle")}</p>
      </div>
      <ul className="cv-cards-grid">
        {CHIEF_VIEWS.map((view) => (
          <ViewCard
            key={view.id}
            view={view}
            strings={strings}
            on={enabledSet !== undefined && enabledSet.has(view.id)}
            canPlaceBeside={!!main && main !== view.id}
            onToggle={() => store.toggle(view.id)}
            onPlace={(placement) => {
              store.show(view.id, placement);
              store.setCatalog(false);
            }}
          />
        ))}
      </ul>
    </section>
  );
}

function ViewCard({
  view,
  strings,
  on,
  canPlaceBeside,
  onToggle,
  onPlace,
}: {
  view: ChiefViewManifest;
  strings: Strings;
  on: boolean;
  canPlaceBeside: boolean;
  onToggle: () => void;
  onPlace: (placement: Placement) => void;
}) {
  const { t } = strings;
  return (
    <li className="cv-card" data-view={view.id} data-on={on ? "" : undefined}>
      <div className="cv-card-head">
        <span className="cv-card-glyph">
          <ViewGlyph glyph={view.glyph} size={16} />
        </span>
        <h3 className="cv-card-title">{t(view.title)}</h3>
        <Switch size="sm" checked={on} aria-label={t(view.title)} onCheckedChange={onToggle} />
      </div>
      <p className="cv-card-description">{t(view.description)}</p>
      <div className="cv-card-place">
        <span className="cv-card-place-label">{t("chiefViews.placement.label")}</span>
        {PLACEMENTS.map((placement) => (
          <button
            key={placement}
            type="button"
            className="cv-segment"
            data-default={placement === view.defaultPlacement ? "" : undefined}
            disabled={placement !== "pane" && !canPlaceBeside}
            onClick={() => onPlace(placement)}
          >
            {t(`chiefViews.placement.${placement}`)}
          </button>
        ))}
      </div>
    </li>
  );
}
