export type OpenDiagram = {
  title: string;
  svg: SVGSVGElement;
};

/** Small external store for the markdown page's diagram zoom lightbox. */
export class DiagramLightboxStore {
  private current: OpenDiagram | null = null;
  private readonly listeners = new Set<() => void>();

  readonly subscribe = (listener: () => void): (() => void) => {
    this.listeners.add(listener);
    return () => {
      this.listeners.delete(listener);
    };
  };

  readonly getSnapshot = (): OpenDiagram | null => this.current;

  open(title: string, svg: SVGSVGElement): void {
    this.current = { title, svg };
    this.emit();
  }

  close(): void {
    if (!this.current) return;
    this.current = null;
    this.emit();
  }

  private emit(): void {
    for (const listener of this.listeners) listener();
  }
}
