/// <reference types="bun" />
import { createHash } from "node:crypto";
import path from "node:path";
import ts from "typescript";

export type DirectiveKind = "type" | "lint" | "bundler" | "test";

export interface DirectiveComment {
  kind: DirectiveKind;
  text: string;
}

export interface ModuleHashes {
  filePath: string;
  rawHash: string;
  semanticHash: string;
  interfaceHash: string;
  exportedSymbols: string[];
  directives: DirectiveComment[];
  parseMs: number;
}

export type CutoffVerdict = "unchanged" | "semantic-cutoff" | "interface-cutoff" | "interface-changed";

export interface FileCutoffComparison {
  filePath: string;
  verdict: CutoffVerdict;
  before: ModuleHashes;
  after: ModuleHashes;
  exportedSymbolsAdded: string[];
  exportedSymbolsRemoved: string[];
  reason: string;
}

const TYPE_DIRECTIVE_RE = /\/\/\/\s*<reference\b|@ts-(?:expect-error|ignore|nocheck|check)\b|@jsx\w*\b/i;
const LINT_DIRECTIVE_RE = /\b(?:oxlint|eslint|biome|prettier|oxfmt)(?:-[\w-]+|\s+[\w-]+)/i;
const BUNDLER_DIRECTIVE_RE = /@vite-ignore\b|__PURE__|__NO_SIDE_EFFECTS__|@refresh\b|sourceMappingURL=/i;
const TEST_DIRECTIVE_RE = /\b(?:cmux-web-test-[\w-]+|gallery-frame-every-entry)\b/i;

function sha256(text: string): string {
  return createHash("sha256").update(text).digest("hex");
}

function scriptKindForPath(filePath: string): ts.ScriptKind {
  const ext = path.extname(filePath).toLowerCase();
  if (ext === ".tsx") return ts.ScriptKind.TSX;
  if (ext === ".jsx") return ts.ScriptKind.JSX;
  if (ext === ".js" || ext === ".mjs" || ext === ".cjs") return ts.ScriptKind.JS;
  if (ext === ".json") return ts.ScriptKind.JSON;
  return ts.ScriptKind.TS;
}

export function extractDirectives(sourceText: string, filePath: string): DirectiveComment[] {
  const directives: DirectiveComment[] = [];
  const kind = scriptKindForPath(filePath);
  const variant =
    kind === ts.ScriptKind.TSX || kind === ts.ScriptKind.JSX ? ts.LanguageVariant.JSX : ts.LanguageVariant.Standard;
  const scanner = ts.createScanner(ts.ScriptTarget.Latest, false, variant, sourceText);

  while (true) {
    const token = scanner.scan();
    if (token === ts.SyntaxKind.EndOfFileToken) break;
    if (token === ts.SyntaxKind.SingleLineCommentTrivia || token === ts.SyntaxKind.MultiLineCommentTrivia) {
      const raw = scanner.getTokenText().trim();
      if (TYPE_DIRECTIVE_RE.test(raw)) {
        directives.push({ kind: "type", text: raw });
      } else if (TEST_DIRECTIVE_RE.test(raw)) {
        directives.push({ kind: "test", text: raw });
      } else if (LINT_DIRECTIVE_RE.test(raw)) {
        directives.push({ kind: "lint", text: raw });
      } else if (BUNDLER_DIRECTIVE_RE.test(raw)) {
        directives.push({ kind: "bundler", text: raw });
      }
    }
  }
  return directives;
}

function hasModifier(node: ts.Node, kind: ts.SyntaxKind): boolean {
  if (!ts.canHaveModifiers(node)) return false;
  const mods = ts.getModifiers(node);
  return mods !== undefined && mods.some((m) => m.kind === kind);
}

function isExported(node: ts.Node): boolean {
  return hasModifier(node, ts.SyntaxKind.ExportKeyword);
}

function isPrivateMember(node: ts.ClassElement): boolean {
  if (node.name && ts.isPrivateIdentifier(node.name)) return true;
  return hasModifier(node, ts.SyntaxKind.PrivateKeyword);
}

function serializeFullNode(node: ts.Node, out: string[]): void {
  if (ts.isJsxText(node)) {
    out.push(`JsxText:${JSON.stringify(node.text)}`);
    return;
  }
  if (
    ts.isIdentifier(node) ||
    ts.isPrivateIdentifier(node) ||
    ts.isStringLiteral(node) ||
    ts.isNumericLiteral(node) ||
    ts.isBigIntLiteral(node) ||
    ts.isRegularExpressionLiteral(node) ||
    ts.isNoSubstitutionTemplateLiteral(node) ||
    ts.isTemplateHead(node) ||
    ts.isTemplateMiddle(node) ||
    ts.isTemplateTail(node)
  ) {
    out.push(`${node.kind}:${JSON.stringify(node.text)}`);
    return;
  }
  if (ts.isToken(node)) {
    out.push(`T${node.kind}`);
    return;
  }
  out.push(`(${node.kind}`);
  ts.forEachChild(node, (child) => {
    serializeFullNode(child, out);
  });
  out.push(")");
}

function collectBindingNames(name: ts.BindingName, target: Set<string>): void {
  if (ts.isIdentifier(name)) {
    target.add(name.text);
  } else if (ts.isObjectBindingPattern(name) || ts.isArrayBindingPattern(name)) {
    for (const el of name.elements) {
      if (ts.isBindingElement(el)) {
        collectBindingNames(el.name, target);
      }
    }
  }
}

function collectTypeQueryAndHeritageIds(node: ts.Node, refs: Set<string>): void {
  if (ts.isTypeQueryNode(node)) {
    let entity: ts.EntityName = node.exprName;
    while (ts.isQualifiedName(entity)) entity = entity.left;
    refs.add(entity.text);
  } else if (ts.isHeritageClause(node)) {
    for (const expr of node.types) {
      let e: ts.Expression = expr.expression;
      while (ts.isPropertyAccessExpression(e)) e = e.expression;
      if (ts.isIdentifier(e)) refs.add(e.text);
    }
  }
  ts.forEachChild(node, (child) => collectTypeQueryAndHeritageIds(child, refs));
}

function collectExportedSymbols(sf: ts.SourceFile): string[] {
  const symbols = new Set<string>();
  for (const stmt of sf.statements) {
    if (ts.isExportAssignment(stmt)) {
      symbols.add("default");
    } else if (ts.isExportDeclaration(stmt)) {
      if (stmt.exportClause && ts.isNamedExports(stmt.exportClause)) {
        for (const el of stmt.exportClause.elements) {
          symbols.add(el.name.text);
        }
      } else if (stmt.exportClause && ts.isNamespaceExport(stmt.exportClause)) {
        symbols.add(stmt.exportClause.name.text);
      } else {
        const mod = stmt.moduleSpecifier && ts.isStringLiteral(stmt.moduleSpecifier) ? stmt.moduleSpecifier.text : "*";
        symbols.add(`*:${mod}`);
      }
    } else if (isExported(stmt)) {
      if (hasModifier(stmt, ts.SyntaxKind.DefaultKeyword)) {
        symbols.add("default");
      }
      if (
        (ts.isFunctionDeclaration(stmt) ||
          ts.isClassDeclaration(stmt) ||
          ts.isInterfaceDeclaration(stmt) ||
          ts.isTypeAliasDeclaration(stmt) ||
          ts.isEnumDeclaration(stmt)) &&
        stmt.name
      ) {
        symbols.add(stmt.name.text);
      } else if (ts.isVariableStatement(stmt)) {
        for (const decl of stmt.declarationList.declarations) {
          collectBindingNames(decl.name, symbols);
        }
      } else if (ts.isModuleDeclaration(stmt) && ts.isIdentifier(stmt.name)) {
        symbols.add(stmt.name.text);
      }
    }
  }
  return [...symbols].sort();
}

function serializeModifiers(node: ts.Node, out: string[]): void {
  if (!ts.canHaveModifiers(node)) return;
  const mods = ts.getModifiers(node);
  if (mods && mods.length > 0) {
    out.push("[M");
    for (const m of mods) serializeFullNode(m, out);
    out.push("]");
  }
  if (ts.canHaveDecorators(node)) {
    const decs = ts.getDecorators(node);
    if (decs && decs.length > 0) {
      out.push("[D");
      for (const d of decs) serializeFullNode(d, out);
      out.push("]");
    }
  }
}

function serializeParameterSignature(param: ts.ParameterDeclaration, out: string[]): void {
  out.push("(PARAM");
  serializeModifiers(param, out);
  if (param.dotDotDotToken) out.push("...");
  serializeFullNode(param.name, out);
  if (param.questionToken || (param.type && param.initializer)) {
    out.push("?");
  }
  if (param.type) {
    out.push(":");
    serializeFullNode(param.type, out);
  } else if (param.initializer) {
    // No explicit type annotation: initializer determines the inferred parameter type!
    out.push("=");
    serializeFullNode(param.initializer, out);
  }
  out.push(")");
}

function serializeFunctionLikeSignature(fn: ts.FunctionLikeDeclarationBase, out: string[], tag: string): void {
  out.push(`(${tag}`);
  serializeModifiers(fn, out);
  if (fn.asteriskToken) out.push("*");
  if (fn.name) serializeFullNode(fn.name, out);
  if (fn.typeParameters) {
    out.push("<");
    for (const tp of fn.typeParameters) serializeFullNode(tp, out);
    out.push(">");
  }
  out.push("(");
  for (const p of fn.parameters) serializeParameterSignature(p, out);
  out.push(")");
  if (fn.type) {
    out.push("->");
    serializeFullNode(fn.type, out);
  }
  out.push(")");
}

function serializeClassInterface(cls: ts.ClassDeclaration, sf: ts.SourceFile, out: string[]): void {
  out.push("(CLASS");
  serializeModifiers(cls, out);
  if (cls.name) serializeFullNode(cls.name, out);
  if (cls.typeParameters) {
    out.push("<");
    for (const tp of cls.typeParameters) serializeFullNode(tp, out);
    out.push(">");
  }
  if (cls.heritageClauses) {
    out.push("[H");
    for (const h of cls.heritageClauses) serializeFullNode(h, out);
    out.push("]");
  }
  out.push("{");
  for (const member of cls.members) {
    if (isPrivateMember(member)) {
      // Preserve nominal typing identity of private members while eliding their types/bodies.
      const isStatic = hasModifier(member, ts.SyntaxKind.StaticKeyword) ? "static:" : "";
      const nameText = member.name ? member.name.getText(sf) : "anon";
      out.push(`(PRIV:${isStatic}${nameText})`);
      continue;
    }
    if (ts.isConstructorDeclaration(member)) {
      serializeFunctionLikeSignature(member, out, "CTOR");
    } else if (ts.isMethodDeclaration(member)) {
      if (member.type !== undefined || !member.body) {
        serializeFunctionLikeSignature(member, out, "METHOD");
      } else {
        serializeFullNode(member, out);
      }
    } else if (ts.isGetAccessorDeclaration(member)) {
      if (member.type !== undefined || !member.body) {
        serializeFunctionLikeSignature(member, out, "GET");
      } else {
        serializeFullNode(member, out);
      }
    } else if (ts.isSetAccessorDeclaration(member)) {
      serializeFunctionLikeSignature(member, out, "SET");
    } else if (ts.isPropertyDeclaration(member)) {
      if (member.type !== undefined) {
        out.push("(PROP");
        serializeModifiers(member, out);
        serializeFullNode(member.name, out);
        if (member.questionToken) out.push("?");
        if (member.exclamationToken) out.push("!");
        out.push(":");
        serializeFullNode(member.type, out);
        out.push(")");
      } else {
        serializeFullNode(member, out);
      }
    } else {
      serializeFullNode(member, out);
    }
  }
  out.push("})");
}

function serializeVariableDeclInterface(
  decl: ts.VariableDeclaration,
  flags: ts.NodeFlags,
  modifiersNode: ts.VariableStatement,
  out: string[],
): void {
  const declKind = (flags & ts.NodeFlags.Const) !== 0 ? "const" : (flags & ts.NodeFlags.Let) !== 0 ? "let" : "var";
  out.push(`(VAR:${declKind}`);
  serializeModifiers(modifiersNode, out);
  serializeFullNode(decl.name, out);
  if (decl.exclamationToken) out.push("!");

  if (decl.type !== undefined) {
    // Explicit type annotation fixes the exported declaration type regardless of initializer expression.
    out.push(":");
    serializeFullNode(decl.type, out);
    out.push(")");
    return;
  }

  if (
    decl.initializer &&
    (ts.isArrowFunction(decl.initializer) || ts.isFunctionExpression(decl.initializer)) &&
    decl.initializer.type !== undefined
  ) {
    out.push("=");
    serializeFunctionLikeSignature(decl.initializer, out, "FN_EXPR");
    out.push(")");
    return;
  }

  // No explicit type annotation and not an explicitly-typed function expression: initializer affects inferred type.
  if (decl.initializer) {
    out.push("=");
    serializeFullNode(decl.initializer, out);
  }
  out.push(")");
}

function computeLeakedLocalNames(sf: ts.SourceFile): Set<string> {
  const leaked = new Set<string>();
  const localDecls = new Map<string, ts.Statement>();

  for (const stmt of sf.statements) {
    if (
      ts.isExportDeclaration(stmt) &&
      !stmt.moduleSpecifier &&
      stmt.exportClause &&
      ts.isNamedExports(stmt.exportClause)
    ) {
      for (const el of stmt.exportClause.elements) {
        leaked.add((el.propertyName ?? el.name).text);
      }
    } else if (ts.isExportAssignment(stmt)) {
      if (ts.isIdentifier(stmt.expression)) {
        leaked.add(stmt.expression.text);
      } else {
        collectTypeQueryAndHeritageIds(stmt.expression, leaked);
      }
    } else if (
      isExported(stmt) ||
      ts.isTypeAliasDeclaration(stmt) ||
      ts.isInterfaceDeclaration(stmt) ||
      ts.isEnumDeclaration(stmt) ||
      ts.isModuleDeclaration(stmt)
    ) {
      collectTypeQueryAndHeritageIds(stmt, leaked);
    }

    if (!isExported(stmt)) {
      if ((ts.isFunctionDeclaration(stmt) || ts.isClassDeclaration(stmt)) && stmt.name) {
        localDecls.set(stmt.name.text, stmt);
      } else if (ts.isVariableStatement(stmt)) {
        for (const d of stmt.declarationList.declarations) {
          const names = new Set<string>();
          collectBindingNames(d.name, names);
          for (const n of names) localDecls.set(n, stmt);
        }
      }
    }
  }

  // Fixed-point expansion: if a leaked local declaration references another local via typeof/extends, include it too.
  const queue = [...leaked];
  while (queue.length > 0) {
    const name = queue.pop()!;
    const decl = localDecls.get(name);
    if (!decl) continue;
    const more = new Set<string>();
    collectTypeQueryAndHeritageIds(decl, more);
    for (const id of more) {
      if (!leaked.has(id)) {
        leaked.add(id);
        queue.push(id);
      }
    }
  }

  return leaked;
}

export function hashModuleSource(filePath: string, sourceText: string): ModuleHashes {
  const t0 = performance.now();
  const rawHash = sha256(sourceText);
  const directives = extractDirectives(sourceText, filePath);
  const sf = ts.createSourceFile(filePath, sourceText, ts.ScriptTarget.Latest, true, scriptKindForPath(filePath));

  // 1. Semantic hash: full normalized AST + all directive comments.
  const semanticTokens: string[] = [];
  for (const d of directives) {
    semanticTokens.push(`DIR:${d.kind}:${d.text}`);
  }
  for (const stmt of sf.statements) {
    serializeFullNode(stmt, semanticTokens);
  }
  const semanticHash = sha256(semanticTokens.join("\x1f"));

  // 2. Public-surface interface hash (Salsa early-cutoff).
  const leakedLocals = computeLeakedLocalNames(sf);
  const ifaceTokens: string[] = [];
  for (const d of directives) {
    if (d.kind === "type") {
      ifaceTokens.push(`DIR:${d.text}`);
    }
  }

  for (const stmt of sf.statements) {
    if (ts.isImportDeclaration(stmt) || ts.isImportEqualsDeclaration(stmt) || ts.isExportDeclaration(stmt)) {
      serializeFullNode(stmt, ifaceTokens);
    } else if (ts.isExportAssignment(stmt)) {
      if (
        (ts.isArrowFunction(stmt.expression) || ts.isFunctionExpression(stmt.expression)) &&
        stmt.expression.type !== undefined
      ) {
        ifaceTokens.push("(EXPORT_DEFAULT");
        serializeFunctionLikeSignature(stmt.expression, ifaceTokens, "FN_EXPR");
        ifaceTokens.push(")");
      } else {
        serializeFullNode(stmt, ifaceTokens);
      }
    } else if (
      ts.isTypeAliasDeclaration(stmt) ||
      ts.isInterfaceDeclaration(stmt) ||
      ts.isEnumDeclaration(stmt) ||
      ts.isModuleDeclaration(stmt)
    ) {
      serializeFullNode(stmt, ifaceTokens);
    } else if (ts.isFunctionDeclaration(stmt)) {
      const included = isExported(stmt) || (stmt.name !== undefined && leakedLocals.has(stmt.name.text));
      if (!included) continue;
      if (stmt.type !== undefined || !stmt.body) {
        serializeFunctionLikeSignature(stmt, ifaceTokens, "FN");
      } else {
        serializeFullNode(stmt, ifaceTokens);
      }
    } else if (ts.isClassDeclaration(stmt)) {
      const included = isExported(stmt) || (stmt.name !== undefined && leakedLocals.has(stmt.name.text));
      if (!included) continue;
      serializeClassInterface(stmt, sf, ifaceTokens);
    } else if (ts.isVariableStatement(stmt)) {
      const exportedStmt = isExported(stmt);
      for (const decl of stmt.declarationList.declarations) {
        const names = new Set<string>();
        collectBindingNames(decl.name, names);
        const leaked = [...names].some((n) => leakedLocals.has(n));
        if (!exportedStmt && !leaked) continue;
        serializeVariableDeclInterface(decl, stmt.declarationList.flags, stmt, ifaceTokens);
      }
    }
    // Non-exported top-level runtime statements are elided from interfaceHash.
  }

  const interfaceHash = sha256(ifaceTokens.join("\x1f"));
  const exportedSymbols = collectExportedSymbols(sf);

  return {
    filePath,
    rawHash,
    semanticHash,
    interfaceHash,
    exportedSymbols,
    directives,
    parseMs: +(performance.now() - t0).toFixed(2),
  };
}

export function compareModuleVersions(filePath: string, beforeText: string, afterText: string): FileCutoffComparison {
  const before = hashModuleSource(filePath, beforeText);
  const after = hashModuleSource(filePath, afterText);
  const beforeSet = new Set(before.exportedSymbols);
  const afterSet = new Set(after.exportedSymbols);
  const exportedSymbolsAdded = after.exportedSymbols.filter((s) => !beforeSet.has(s));
  const exportedSymbolsRemoved = before.exportedSymbols.filter((s) => !afterSet.has(s));

  if (before.rawHash === after.rawHash) {
    return {
      filePath,
      verdict: "unchanged",
      before,
      after,
      exportedSymbolsAdded,
      exportedSymbolsRemoved,
      reason: "identical bytes",
    };
  }
  if (before.semanticHash === after.semanticHash) {
    return {
      filePath,
      verdict: "semantic-cutoff",
      before,
      after,
      exportedSymbolsAdded,
      exportedSymbolsRemoved,
      reason: "comments/whitespace/formatting only (semanticHash identical -> full early-cutoff)",
    };
  }
  if (before.interfaceHash === after.interfaceHash) {
    return {
      filePath,
      verdict: "interface-cutoff",
      before,
      after,
      exportedSymbolsAdded,
      exportedSymbolsRemoved,
      reason:
        "private or explicitly-typed implementation body only (interfaceHash identical -> downstream type/interface early-cutoff)",
    };
  }
  return {
    filePath,
    verdict: "interface-changed",
    before,
    after,
    exportedSymbolsAdded,
    exportedSymbolsRemoved,
    reason: "exported public surface or inferred type signature changed (full downstream invalidation)",
  };
}
