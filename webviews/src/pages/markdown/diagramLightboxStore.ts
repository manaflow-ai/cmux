export type OpenDiagram = {
  title: string;
  svg: SVGSVGElement;
};

/** Small external store for the markdown page's diagram zoom lightbox. */
export class DiagramLightboxStore {
  private current: OpenDiagram | null = null;
  private readonly listeners = new Set<() => void>();
  private listenersSnapshot: (() => void)[] | null = null;

  readonly subscribe = (listener: () => void): (() => void) => {
    this.listeners.add(listener);
    this.listenersSnapshot = null;
    return () => {
      if (this.listeners.delete(listener)) this.listenersSnapshot = null;
    };
  };

  readonly getSnapshot = (): OpenDiagram | null => this.current;

  open(title: string, svg: SVGSVGElement): void {
    if (this.current && this.current.title === title && this.current.svg === svg) return;
    this.current = { title, svg };
    this.emit();
  }

  close(): void {
    if (!this.current) return;
    this.current = null;
    this.emit();
  }

  private emit(): void {
    const size = this.listeners.size;
    if (size === 0) return;
    if (size === 1) {
      for (const listener of this.listeners) {
        listener();
        return;
      }
    }
    if (this.listenersSnapshot === null) this.listenersSnapshot = Array.from(this.listeners);
    const snapshot = this.listenersSnapshot;
    for (let i = 0; i < snapshot.length; i += 1) snapshot[i]!();
  }
}
