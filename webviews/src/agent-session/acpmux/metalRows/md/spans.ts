// The words `renderInline` returns, read from its elements without drawing them: a tag is a style or a line
// break, and a component is read by its own reader (chips.ts), from the props it was given.
import { Fragment, isValidElement, type ReactNode } from "react";
import type { Reading } from "./reading";
import type { MetalInline, MetalSpan } from "./schema";

export type Span = Exclude<MetalSpan, string>;

/** Where words are read: the block they are in, the folders the reply names, and the style around them. */
export type At = { reading: Reading; folders: readonly string[]; f: number };

const BOLD = 1;
const ITALIC = 2;
const STRUCK = 4;
export const CODE = 8;

const STYLES: Readonly<Record<string, number>> = { strong: BOLD, em: ITALIC, del: STRUCK, code: CODE };

export type Reader = (props: never, at: At) => MetalSpan[];

/** Components and tags met that no reader reads: a test keeps this empty. */
export const unread = new Set<string>();

const readers = new Map<unknown, Reader>();
const tags = new Map<string, Reader>();

/** Reads every element of `component` by `read`. */
export function reads<Props>(component: (props: Props) => ReactNode, read: (props: Props, at: At) => MetalSpan[]) {
  readers.set(component, read as Reader);
}

/** Reads a tag with class `name` by `read`: a chip drawn without a component of its own. */
export function readsTag(tag: string, name: string, read: (props: TagProps, at: At) => MetalSpan[]) {
  tags.set(`${tag}.${name}`, read as Reader);
}

export type TagProps = { className?: string; href?: string; children?: ReactNode };

/** Another element whose children are read as if it were not there, `at` what it says. */
export function readsThrough<Props extends { children?: ReactNode }>(type: unknown, at: (props: Props, at: At) => At) {
  readers.set(type, ((props: Props, outer: At) => spansOf(props.children, at(props, outer))) as Reader);
}

const styled = (t: string, f: number): MetalSpan => (f ? { t, f } : t);

const isWords = (span: MetalSpan): boolean =>
  typeof span === "string" || Object.keys(span).every((key) => key === "t" || key === "f");
const textOf = (span: MetalSpan): string => (typeof span === "string" ? span : span.t);
const styleOf = (span: MetalSpan): number => (typeof span === "string" ? 0 : (span.f ?? 0));

/** Puts `span` on the end of `out`, words of one style as one span. */
function put(out: MetalSpan[], span: MetalSpan): void {
  if (span === "") return;
  const last = out.at(-1);
  if (last !== undefined && isWords(last) && isWords(span) && styleOf(last) === styleOf(span))
    out[out.length - 1] = styled(textOf(last) + textOf(span), styleOf(span));
  else out.push(span);
}

export function spansOf(node: ReactNode, at: At, out: MetalSpan[] = []): MetalSpan[] {
  if (node === null || node === undefined || typeof node === "boolean") return out;
  if (typeof node === "string" || typeof node === "number" || typeof node === "bigint") {
    put(out, styled(String(node), at.f));
    return out;
  }
  if (Array.isArray(node)) {
    for (const child of node as ReactNode[]) spansOf(child, at, out);
    return out;
  }
  if (!isValidElement<TagProps>(node)) {
    unread.add("a node that is no element");
    return out;
  }
  const { type, props } = node;
  if (type === Fragment) return spansOf(props.children, at, out);
  if (typeof type === "string") return tag(type, props, at, out);
  const read = readers.get(type);
  if (read) for (const span of read(props as never, at)) put(out, span);
  else {
    unread.add(nameOf(type));
    spansOf(props.children, at, out);
  }
  return out;
}

function tag(type: string, props: TagProps, at: At, out: MetalSpan[]): MetalSpan[] {
  const style = STYLES[type];
  if (style !== undefined) return spansOf(props.children, { ...at, f: at.f | style }, out);
  if (type === "br") put(out, styled("\n", at.f));
  if (type === "br" || type === "wbr") return out;
  const names = (props.className ?? "").split(" ");
  const read = names.map((name) => tags.get(`${type}.${name}`)).find(Boolean);
  if (read) for (const span of read(props as never, at)) put(out, span);
  else {
    // Words kept on one line (softBreaksModel.tsx) are words.
    if (!names.includes("cv-nobr")) unread.add(`<${type} class="${props.className ?? ""}">`);
    spansOf(props.children, at, out);
  }
  return out;
}

const nameOf = (type: unknown): string => {
  const { displayName, name } = type as { displayName?: string; name?: string };
  return displayName ?? name ?? "a component with no name";
};

/** `spans` as a block has them: one string when all of it is plain. */
export function inlineOf(spans: MetalSpan[]): MetalInline {
  if (spans.length === 0) return "";
  const [only] = spans;
  return spans.length === 1 && typeof only === "string" ? only : spans;
}

/** A chip whose words are `label`: in their own styles too, when they have any. */
export function chipOf(label: ReactNode, at: At, chip: Omit<Span, "t" | "l" | "f">): MetalSpan {
  const words = spansOf(label, { ...at, f: 0 });
  const plain = words.every((span) => typeof span === "string");
  return {
    t: words.map(textOf).join(""),
    ...(!plain && { l: words }),
    ...(at.f && { f: at.f }),
    ...chip,
  };
}

/** `label`'s words, no chip of their own. */
export const wordsOf = (label: ReactNode, at: At): string => spansOf(label, at).map(textOf).join("");
