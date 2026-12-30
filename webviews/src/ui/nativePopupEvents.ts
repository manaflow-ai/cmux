import { nativePopupRows, type NativePopupEvent, type NativePopupModel, type NativePopupRow } from "./popupProtocol";

type Identity = { fingerprint: string; since: number; row: NativePopupRow };

/** One entry per live control, never a history of every descriptor sent while typing. */
export class NativePopupEventFence {
  private rows = new Map<string, Identity>();
  private search?: { fingerprint: string; since: number; field: NonNullable<NativePopupModel["search"]> };
  private railed = false;

  reset() {
    this.rows.clear();
    this.search = undefined;
    this.railed = false;
  }

  update(model: NativePopupModel) {
    const next = new Map<string, Identity>();
    const field = (v: string | number | boolean | undefined): string =>
      v === undefined
        ? "-"
        : typeof v === "string"
          ? `s${v.length}:${v}`
          : typeof v === "boolean"
            ? v
              ? "T"
              : "F"
            : `n${v}`;
    const visit = (rows: NativePopupRow[], ancestryKey: string) => {
      for (const row of rows) {
        if (row.disabled) continue;
        let opts = "-";
        if (row.options) {
          opts = `${row.options.length}[`;
          for (let i = 0; i < row.options.length; i += 1) {
            const option = row.options[i]!;
            opts += `${field(option.id)},${field(option.disabled)};`;
          }
        }
        let stops = "-";
        if (row.slider) {
          const list = row.slider.stops;
          stops = `${list.length}[`;
          for (let i = 0; i < list.length; i += 1) stops += `${field(list[i]!.value)},`;
        }
        const fingerprint = `${ancestryKey}|${row.kind}|${field(row.kind === "action" ? row.value : undefined)}|${field(row.kind === "toggle" ? row.checked : undefined)}|${field(row.kind === "choice" ? row.value : undefined)}|${field(row.completion)}|${field(row.keepOpen)}|${opts}|${field(row.minimum)}|${field(row.maximum)}|${field(row.step)}|${stops}`;
        const prior = this.rows.get(row.id);
        next.set(row.id, {
          fingerprint,
          since: prior?.fingerprint === fingerprint ? prior.since : model.revision,
          row,
        });
        for (const action of row.actions ?? []) {
          if (action.disabled) continue;
          const identity = `${fingerprint.length}:${fingerprint}|${row.id.length}:${row.id}|accessory|${field(action.keepOpen)}`;
          const old = this.rows.get(action.id);
          next.set(action.id, {
            fingerprint: identity,
            since: old?.fingerprint === identity ? old.since : model.revision,
            row: { ...action, kind: "action" },
          });
        }
        if (row.children) visit(row.children, `${ancestryKey}${row.id.length}:${row.id}/`);
      }
    };
    visit(nativePopupRows(model), "");
    this.rows = next;
    this.railed = (model.rail?.length ?? 0) > 0;
    if (model.search && !model.search.disabled) {
      const fingerprint = model.search.id;
      this.search = {
        fingerprint,
        since: this.search?.fingerprint === fingerprint ? this.search.since : model.revision,
        field: model.search,
      };
    } else this.search = undefined;
  }

  accepts(event: NativePopupEvent): boolean {
    const search = this.search && event.revision >= this.search.since ? this.search.field : undefined;
    const identity = event.id === undefined ? undefined : this.rows.get(event.id);
    const row = identity && event.revision >= identity.since ? identity.row : undefined;
    if (
      event.editSequence !== undefined &&
      event.type !== "search" &&
      !(event.type === "change" && row?.kind === "textField")
    )
      return false;
    // An edit at or below the sequence the descriptor already acknowledges is stale: newer text won.
    if (event.editSequence !== undefined) {
      const acknowledged = event.type === "search" ? search?.editSequence : row?.editSequence;
      if (acknowledged !== undefined && event.editSequence <= acknowledged) return false;
    }
    switch (event.type) {
      case "search":
        return search !== undefined && search.id === event.id && event.value !== undefined;
      case "submit":
        return (
          search?.submitOnReturn === true && event.value !== undefined && (event.id === undefined || row !== undefined)
        );
      case "complete":
        return (
          search?.completeOnTab === true &&
          row?.kind === "action" &&
          row.completion !== undefined &&
          row.completion === event.value
        );
      case "pick":
        return row?.kind === "action";
      case "highlight":
        return row !== undefined && row.kind !== "separator" && row.kind !== "section" && row.kind !== "text";
      case "change":
        if (row?.kind === "choice")
          return row.options?.some((option) => option.id === event.value && !option.disabled) === true;
        return row !== undefined && (row.kind === "toggle" || row.kind === "slider" || row.kind === "textField");
      case "navigate":
        return this.railed && event.id === undefined && (event.value === "next" || event.value === "previous");
      case "dismiss":
        return true;
    }
  }
}
