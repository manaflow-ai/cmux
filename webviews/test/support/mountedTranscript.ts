/// Read the component that actually owns the mounted scroller, rather than inferring it from flags.
/// These fixtures run React's development build, whose host nodes retain their owning fiber.
export function mountedTranscript(root: ParentNode = document): string | undefined {
  type Fiber = { type?: { name?: string; type?: { name?: string } }; return?: Fiber };
  const node = root.querySelector(".acpmux-scroll");
  if (!node) return undefined;
  const key = Object.keys(node).find((name) => name.startsWith("__reactFiber$"));
  if (!key) return undefined;
  let fiber = (node as unknown as Record<string, Fiber>)[key];
  while (fiber) {
    const name = fiber.type?.name ?? fiber.type?.type?.name;
    if (name === "TanStackTranscript" || name === "AnchoredList" || name === "TranscriptView") return name;
    fiber = fiber.return!;
  }
  return undefined;
}
