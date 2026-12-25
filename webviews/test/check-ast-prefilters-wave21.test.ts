import { describe, expect, test } from "bun:test";
import { findCssBypasses, findJsxBypasses } from "../scripts/check-surface-bypass";
import { inlineSvgs } from "../scripts/check-transcript-icons";
import { findUnboundedListMaps } from "../scripts/check-unbounded-list-maps";
import { findWholeListRows } from "../scripts/check-whole-list-rows";

describe("AST check raw-source fast-skip soundness", () => {
  test("check-surface-bypass catches JSX button/title variants, escapes, and CSS bypasses", () => {
    expect(
      findJsxBypasses("src/a.tsx", "export const A = ({ title }: { title: string }) => <div>{title}</div>;"),
    ).toEqual([]);
    expect(findJsxBypasses("src/a.tsx", "export const A = () => <button>ok</button>;")).toHaveLength(1);
    expect(findJsxBypasses("src/a.tsx", "export const A = () => < button>ok</button>;")).toHaveLength(1);
    expect(findJsxBypasses("src/a.tsx", "export const A = () => </*c*/button>ok</button>;")).toHaveLength(1);
    expect(findJsxBypasses("src/a.tsx", "export const A = () => < // c\nbutton>ok</button>;")).toHaveLength(1);
    expect(
      findJsxBypasses("src/a.tsx", String.raw`export const A = () => <b\u0075tton>ok</b\u0075tton>;`),
    ).toHaveLength(1);
    expect(findJsxBypasses("src/a.tsx", 'export const A = () => <div className="a"title="tip" />;')).toHaveLength(1);
    expect(findJsxBypasses("src/a.tsx", "export const A = (p: object) => <div title {...p} />;")).toHaveLength(1);
    expect(findJsxBypasses("src/a.tsx", "export const A = () => <div title disabled />;")).toHaveLength(1);
    expect(findJsxBypasses("src/a.tsx", "export const A = () => <div title é />;")).toHaveLength(1);
    expect(findJsxBypasses("src/a.tsx", String.raw`export const A = () => <div tit\u006ce="tip" />;`)).toHaveLength(1);

    expect(findCssBypasses("src/a.css", ".card { color: red; padding: 4px; }")).toEqual([]);
    expect(findCssBypasses("src/a.css", ".card { backdrop-filter: blur(8px); }")).toHaveLength(1);
    expect(
      findCssBypasses("src/a.css", ".card { box-/*c*/shadow: 0 2px 4px #000; border-radius: 8px; background: #fff; }"),
    ).toHaveLength(1);
    expect(findCssBypasses("src/a.css", ".ui-surface { color: red; }")).toHaveLength(1);
  });

  test("check-whole-list-rows catches row reads, comment .map, snapshot lists, and avoids backtracking", () => {
    expect(
      findWholeListRows(
        "src/a.tsx",
        "export function Plain({ rows }: { rows: number[] }) { return <div>{rows.length}</div>; }",
      ),
    ).toEqual([]);
    expect(
      findWholeListRows(
        "src/a.tsx",
        "export function SessionRow({ sessions }: { sessions: string[] }) { return <div>{sessions.length}</div>; }",
      ),
    ).toHaveLength(1);
    expect(
      findWholeListRows(
        "src/a.tsx",
        "function Entry(p: { snapshot: { rows: string[] } }) { return <div>{p.snapshot.rows.length}</div>; }\nexport const List = (xs: string[]) => xs\n  .map((x) => <Entry snapshot={{ rows: [x] }} />);",
      ),
    ).toHaveLength(1);
    expect(
      findWholeListRows(
        "src/a.tsx",
        "function Entry(p: { snapshot: { rows: string[] } }) { return <div>{p.snapshot.rows.length}</div>; }\nexport const List = (xs: string[]) => xs. // render\n  map((x) => <Entry snapshot={{ rows: [x] }} />);",
      ),
    ).toHaveLength(1);
    expect(
      findWholeListRows(
        "src/a.tsx",
        String.raw`export function SessionR\u006fw({ sess\u0069ons }: { sessions: string[] }) { return <div>{sess\u0069ons.length}</div>; }`,
      ),
    ).toHaveLength(1);
    const repeatedComments = 'export const s = ".' + "/*a*/ ".repeat(2000) + 'x";';
    expect(findWholeListRows("src/a.tsx", repeatedComments)).toEqual([]);
  });

  test("check-unbounded-list-maps catches data-list maps, escapes, comment .map, and avoids backtracking", () => {
    expect(findUnboundedListMaps("src/a.tsx", "export const A = () => <div>ok</div>;")).toEqual([]);
    expect(
      findUnboundedListMaps(
        "src/a.tsx",
        "export const A = (items: string[]) => <ul>{items\n  .map((x) => <li key={x}>{x}</li>)}</ul>;",
      ),
    ).toHaveLength(1);
    expect(
      findUnboundedListMaps(
        "src/a.tsx",
        "export const A = (items: string[]) => <ul>{items. // render\n  map((x) => <li key={x}>{x}</li>)}</ul>;",
      ),
    ).toHaveLength(1);
    expect(
      findUnboundedListMaps(
        "src/a.tsx",
        String.raw`export const A = (obj: { items: string[] }) => <ul>{obj["\x69tems"].map((x) => <li key={x}>{x}</li>)}</ul>;`,
      ),
    ).toHaveLength(1);
    expect(
      findUnboundedListMaps(
        "src/a.tsx",
        String.raw`export const A = (obj: { rows: string[] }) => <ul>{obj["r\ows"].map((x) => <li key={x}>{x}</li>)}</ul>;`,
      ),
    ).toHaveLength(1);
    expect(
      findUnboundedListMaps(
        "src/a.tsx",
        'export const A = (obj: { rows: string[] }) => <ul>{obj["r\\\rows"].map((x) => <li key={x}>{x}</li>)}</ul>;',
      ),
    ).toHaveLength(1);
    expect(
      findUnboundedListMaps(
        "src/a.tsx",
        String.raw`export const A = (items: string[]) => <ul>{items.m\u0061p((x) => <li key={x}>{x}</li>)}</ul>;`,
      ),
    ).toHaveLength(1);
    const repeatedComments = 'export const s = ".' + "/*a*/ ".repeat(2000) + 'x";';
    expect(findUnboundedListMaps("src/a.tsx", repeatedComments)).toEqual([]);
  });

  test("check-transcript-icons catches inline svg tags, whitespace/comments, and unicode escapes", () => {
    expect(inlineSvgs("Plain.tsx", "export const Plain = () => <div>icon</div>;")).toEqual([]);
    expect(inlineSvgs("Plain.tsx", "export const Plain = () => <svg><path /></svg>;")).toHaveLength(1);
    expect(inlineSvgs("Plain.tsx", "export const Plain = () => < svg />;")).toHaveLength(1);
    expect(inlineSvgs("Plain.tsx", "export const Plain = () => </*c*/svg />;")).toHaveLength(1);
    expect(inlineSvgs("Plain.tsx", "export const Plain = () => < // c\nsvg />;")).toHaveLength(1);
    expect(inlineSvgs("Plain.tsx", String.raw`export const Plain = () => <s\u0076g />;`)).toHaveLength(1);
  });
});
