// Pointer tracking for the floating preview's header and resize grip.
type CaptureTarget = Pick<HTMLElement, "setPointerCapture" | "hasPointerCapture" | "releasePointerCapture">;
type DockPointer = Pick<PointerEvent, "pointerId" | "clientX" | "clientY"> & { currentTarget: CaptureTarget };
type Kind = "move" | "resize";
type ActiveDrag = { kind: Kind; pointerId: number; target: CaptureTarget; x: number; y: number };

export class DockGesture {
  private active: ActiveDrag | undefined;

  begin(kind: Kind, pointer: DockPointer): boolean {
    this.active = {
      kind,
      pointerId: pointer.pointerId,
      target: pointer.currentTarget,
      x: pointer.clientX,
      y: pointer.clientY,
    };
    pointer.currentTarget.setPointerCapture(pointer.pointerId);
    return true;
  }

  track(pointer: DockPointer): { kind: Kind; dx: number; dy: number } | undefined {
    const from = this.active;
    if (!from) return;
    const dx = pointer.clientX - from.x;
    const dy = pointer.clientY - from.y;
    this.active = { ...from, x: pointer.clientX, y: pointer.clientY };
    return { kind: from.kind, dx, dy };
  }

  end(pointer: DockPointer): void {
    this.active = undefined;
    if (pointer.currentTarget.hasPointerCapture(pointer.pointerId)) {
      pointer.currentTarget.releasePointerCapture(pointer.pointerId);
    }
  }
}
