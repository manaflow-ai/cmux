/** Compiles a WebAssembly file of this build. It is stored compressed, because a host may send files as they are. */
export async function compileFile(url: string, name: string): Promise<WebAssembly.Module> {
  const answer = await fetch(url);
  if (!answer.ok) throw new Error(`${name}: ${answer.status}`);
  const bytes = await answer.arrayBuffer();
  // A host that knows the name may have sent it as compressed content, and then the browser has opened it.
  const [a, b] = new Uint8Array(bytes);
  if (a !== 0x1f || b !== 0x8b) return WebAssembly.compile(bytes);
  const open = new Blob([bytes]).stream().pipeThrough(new DecompressionStream("gzip"));
  return WebAssembly.compile(await new Response(open).arrayBuffer());
}
