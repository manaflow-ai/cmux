// The New Tab widget grid (`cmux.widget/1`), drawn as Apple draws widgets: a grid of tiles on one
// unit (small 1x1, medium 2x1, large 2x2), each a rounded card around the widget's own scene (the
// SDK's WidgetFrame draws the 16 pt content inset; the card draws the shape). The person places,
// sizes, moves and removes them in edit mode (Edit Widgets); the layout, the sizes a widget may take
// and its refresh budget are the daemon's (AppWidgetsClient), and every open page follows an edit.
//
// Cost: nothing mounts while no tile is placed. The page lists widgets once (and again only on
// `apps-widgets-changed`); with none installed and none placed it draws nothing at all. A tile out
// of view or on a hidden page is reported hidden, so its widget gets no ticks.
//
// Let it crash: a tile whose widget threw keeps its last scene, dimmed, with "Updating..." while the
// daemon mounts it again; a tile whose app is gone says so in its own card. No tile's state touches
// another, and the page around the grid is never blanked: a render error in one tile draws only that
// tile's "unavailable" card, and one in the grid itself draws no grid, so the composer, the other
// tiles and an extension's room over the composer (`tabs.newTabApp`) stay (error boundaries below).
import { startVisibleInterval } from "../../../ui/visibleInterval";
import { useEffect, useRef, useState, useSyncExternalStore } from "react";
import { SceneRenderer } from "../../../apps/scene/SceneRenderer";
import { observeTileVisibility } from "../../../apps/scene/widgetVisibility";
import {
  AppWidgetsClient,
  type WidgetInfo,
  type WidgetMeter,
  type WidgetTileMount,
  type WidgetTilePlacement,
} from "../../../apps/scene/widgetsClient";
import type { PageClient } from "../../../pages/shared/pageClient";
import { AttachmentPreviewBoundary } from "../composer/AttachmentPreviewBoundary";
import { Icon } from "../icons/Icon";
import { AddWidgetGallery, type AddWidgetLook } from "./AddWidgetGallery";
import { useNt } from "./strings";
import { GridWidgetFrame, type WidgetEditLook } from "./WidgetEditing";
import { moveEdit, useWidgetEditing } from "./widgetEditingModel";
import { useNewTabWidgets } from "./newTabWidgetsHost";
import "./widgets.css";
import { WithFacts } from "../chips/FactsHoverCard";

/// The tile card: translucent material over the page (glass, macOS Sonoma's desktop widgets), an
/// opaque card (solid, the iPad Home Screen), or the accent-tinted material (tinted, Sonoma's widgets
/// behind a window).
export type WidgetTileLook = "glass" | "solid" | "tinted";

/// While edit mode shows the meter, it reads the daemon's counts this often.
const METER_MS = 5000;

type NewTabWidgetsProps = {
  client?: PageClient | null;
  tileLook?: WidgetTileLook;
  editLook?: WidgetEditLook;
  galleryLook?: AddWidgetLook;
  /// The gallery's states: edit mode or the Add Widget sheet open from the start.
  initialEditing?: boolean;
  initialGallery?: boolean;
};

/// Nothing the grid draws can take the page down: a render error anywhere in it (past a tile's own
/// boundary) draws no grid until the page mounts it again.
const GRID = {};

export function NewTabWidgets(props: NewTabWidgetsProps) {
  return (
    <AttachmentPreviewBoundary
      attachment={GRID}
      fallback={null}
      failure="New Tab widget grid failed to draw; the page goes on without it"
    >
      <WidgetGrid {...props} />
    </AttachmentPreviewBoundary>
  );
}

function WidgetGrid({
  client: injected,
  tileLook = "glass",
  editLook = "badge",
  galleryLook = "rows",
  initialEditing = false,
  initialGallery = false,
}: NewTabWidgetsProps) {
  const nt = useNt();
  const { client, owner, view } = useNewTabWidgets(injected);
  const editing = useWidgetEditing(initialEditing);
  const [gallery, setGallery] = useState(initialGallery);
  const meters = useMeters(owner, editing.editing, view.tiles);
  // An older host, or nothing installed and nothing placed: no grid and no affordance.
  if (!owner || !view.supported || (view.widgets.length === 0 && view.tiles.length === 0)) return null;
  const byApp = new Map<string, WidgetInfo>();
  for (let i = 0; i < view.widgets.length; i += 1) {
    const widget = view.widgets[i]!;
    byApp.set(widget.app, widget);
  }
  const order: string[] = [];
  if (editing.editing) {
    for (let i = 0; i < view.tiles.length; i += 1) order.push(view.tiles[i]!.instance);
  }
  return (
    <section
      className="nt-widgets"
      aria-label={nt("widgets.label")}
      data-look={tileLook}
      data-editing={editing.editing || undefined}
      data-edit-look={editLook}
    >
      {view.tiles.length > 0 && (
        <div className="nt-widget-grid">
          {view.tiles.map((placement) => {
            const info = byApp.get(placement.app);
            const label = info?.title ?? placement.app;
            const tile = <WidgetTile key={placement.instance} owner={owner} placement={placement} label={label} />;
            if (!editing.editing) return tile;
            const meter = meters.get(placement.instance);
            return (
              <GridWidgetFrame
                key={placement.instance}
                id={placement.instance}
                label={label}
                order={order}
                size={placement.size}
                sizes={info?.sizes ?? [placement.size]}
                look={editLook}
                meter={meter && meterLine(nt, meter)}
                onRemove={() => void owner.edit({ op: "remove", instance: placement.instance })}
                onMove={(instance, next) => {
                  const edit = moveEdit(order, next, instance);
                  if (edit) void owner.edit(edit);
                }}
                onResize={(size) => void owner.edit({ op: "resize", instance: placement.instance, size })}
              >
                {tile}
              </GridWidgetFrame>
            );
          })}
        </div>
      )}
      <div className="nt-widget-bar">
        {editing.editing ? (
          <>
            <button
              type="button"
              className="nt-widget-bar-button ui-btn"
              data-edit="add"
              onClick={() => setGallery(true)}
            >
              <Icon name="action.add" size={12} />
              <span>{nt("widgets.add")}</span>
            </button>
            <button
              type="button"
              className="nt-widget-bar-button ui-btn"
              data-edit="done"
              data-primary=""
              onClick={() => editing.setEditing(false)}
            >
              {nt("widgets.done")}
            </button>
          </>
        ) : (
          <button
            type="button"
            className="nt-widget-bar-button ui-btn"
            data-edit="start"
            onClick={() => editing.setEditing(true)}
          >
            {nt("widgets.edit")}
          </button>
        )}
      </div>
      {gallery && (
        <AddWidgetGallery
          open
          onOpenChange={setGallery}
          widgets={view.widgets}
          client={client}
          look={galleryLook}
          onAdd={(widget: WidgetInfo, size) => {
            void owner.edit({ op: "add", app: widget.app, size });
            setGallery(false);
            editing.setEditing(true);
          }}
        />
      )}
    </section>
  );
}

/** One placed widget: its scene in the tile card, kept and dimmed while it is stale. */
export function WidgetTile({
  owner,
  placement,
  label,
}: {
  owner: AppWidgetsClient;
  placement: WidgetTilePlacement;
  label: string;
}) {
  const tile = owner.tile(placement.instance);
  const ref = useRef<HTMLDivElement>(null);
  useEffect(() => {
    const element = ref.current;
    if (!element || !tile) return;
    return observeTileVisibility(element, tile);
  }, [tile]);
  if (!tile) return null;
  return (
    <div ref={ref} className="nt-widget-tile" data-size={placement.size} data-app={placement.app}>
      {/* A throw while this tile draws shows only its own card as unavailable; a new mount (the
          daemon's remount, a resize) tries again. */}
      <AttachmentPreviewBoundary
        attachment={tile}
        fallback={<UnavailableCard size={placement.size} label={label} />}
        failure={`New Tab widget ${placement.app} failed to draw; showing its card as unavailable`}
      >
        <TileBody tile={tile} label={label} />
      </AttachmentPreviewBoundary>
    </div>
  );
}

function TileBody({ tile, label }: { tile: WidgetTileMount; label: string }) {
  const nt = useNt();
  const store = tile.mount.store;
  const status = useSyncExternalStore(store.subscribeStatus, store.getStatus, store.getStatus);
  const health = useSyncExternalStore(tile.subscribeHealth, tile.getHealth, tile.getHealth);
  const failed = status.state === "failed";
  const stale = health.stale || status.state === "disconnected";
  return (
    <section
      className="nt-widget-card ui-glass"
      data-size={tile.placement.size}
      data-status={status.state}
      data-stale={stale || undefined}
      aria-label={label}
      aria-busy={status.state === "loading"}
    >
      {failed ? (
        <UnavailableNotice label={label} />
      ) : (
        <SceneRenderer store={store} dispatch={tile.mount.dispatch} resolveAsset={tile.mount.resolveAsset} />
      )}
      {stale && !failed && (
        <WithFacts facts={[{ value: health.reason ?? "" }]}>
          {(facts) => (
            <output {...facts} className="nt-widget-stale">
              {nt("widgets.updating")}
            </output>
          )}
        </WithFacts>
      )}
    </section>
  );
}

function UnavailableNotice({ label }: { label: string }) {
  const nt = useNt();
  return (
    <output className="nt-widget-notice">
      <Icon name="status.attention" size={12} />
      <span>{nt("widgets.unavailable", { name: label })}</span>
    </output>
  );
}

/** A tile that threw while it drew: its card, saying so, in the tile's own place. */
function UnavailableCard({ size, label }: { size: WidgetTilePlacement["size"]; label: string }) {
  return (
    <section className="nt-widget-card ui-glass" data-size={size} data-status="failed" aria-label={label}>
      <UnavailableNotice label={label} />
    </section>
  );
}

function meterLine(nt: ReturnType<typeof useNt>, meter: WidgetMeter): string {
  const values = { ticks: String(meter.ticks), held: String(meter.held) };
  return meter.everySeconds
    ? nt("widgets.meter", { ...values, every: String(meter.everySeconds) })
    : nt("widgets.meter.static", values);
}

/** The edit mode's meter, by tile: read on entering edit mode and every few seconds while in it. */
function useMeters(
  owner: AppWidgetsClient | undefined,
  editing: boolean,
  tiles: readonly WidgetTilePlacement[],
): ReadonlyMap<string, WidgetMeter> {
  const [meters, setMeters] = useState<ReadonlyMap<string, WidgetMeter>>(new Map());
  // A resize or a remount gives a tile a new mount: read again for it.
  let shape = "";
  for (let i = 0; i < tiles.length; i += 1) {
    const tile = tiles[i]!;
    shape = i === 0 ? `${tile.instance}:${tile.size}` : `${shape},${tile.instance}:${tile.size}`;
  }
  useEffect(() => {
    if (!owner || !editing || shape === "") return;
    let live = true;
    const read = () =>
      void owner.meters().then((rows) => {
        if (!live) return;
        const next = new Map<string, WidgetMeter>();
        for (let i = 0; i < rows.length; i += 1) {
          const row = rows[i]!;
          next.set(row.instance, row);
        }
        setMeters(next);
      });
    const stop = startVisibleInterval(read, METER_MS, { immediate: true });
    return () => {
      live = false;
      stop();
    };
  }, [owner, editing, shape]);
  return meters;
}
