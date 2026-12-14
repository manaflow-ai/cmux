// Pointer tracking for the floating preview's header and resize grip.
type CaptureTarget = Pick<HTMLElement, "setPointerCapture" | "hasPointerCapture" | "releasePointerCapture">;
type DockPointer = Pick<PointerEvent, "pointerId" | "clientX" | "clientY"> & { currentTarget: CaptureTarget };
type Kind = "move" | "resize";
type ActiveDrag = { kind: Kind; pointerId: number; target: CaptureTarget; x: number; y: number };

export class DockGesture {
  private active: ActiveDrag | undefined;

  begin(kind: Kind, pointer: DockPointer): boolean {
    const from = this.active;
    if (from?.target.hasPointerCapture(from.pointerId)) return false;
    this.active = undefined;
    try {
      pointer.currentTarget.setPointerCapture(pointer.pointerId);
    } catch {
      // The pointer may have gone away before capture was requested.
      return false;
    }
    if (!pointer.currentTarget.hasPointerCapture(pointer.pointerId)) return false;
    this.active = {
      kind,
      pointerId: pointer.pointerId,
      target: pointer.currentTarget,
      x: pointer.clientX,
      y: pointer.clientY,
    };
    return true;
  }

  track(pointer: DockPointer): { kind: Kind; dx: number; dy: number } | undefined {
    const from = this.active;
    if (!from || from.pointerId !== pointer.pointerId || from.target !== pointer.currentTarget) return;
    if (!from.target.hasPointerCapture(from.pointerId)) {
      this.active = undefined;
      return;
    }
    const dx = pointer.clientX - from.x;
    const dy = pointer.clientY - from.y;
    this.active = { ...from, x: pointer.clientX, y: pointer.clientY };
    return { kind: from.kind, dx, dy };
  }

  end(pointer: DockPointer): void {
    const from = this.active;
    if (!from || from.pointerId !== pointer.pointerId || from.target !== pointer.currentTarget) return;
    this.active = undefined;
    if (from.target.hasPointerCapture(from.pointerId)) {
      from.target.releasePointerCapture(from.pointerId);
    }
  }
}
