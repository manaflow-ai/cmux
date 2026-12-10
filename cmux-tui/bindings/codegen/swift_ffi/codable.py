"""Render Codable conformances for hand-written Swift types from the serde wire of their Rust twins.

A bindings file's `codable` names Rust types (`module::Name`) whose Swift twin stays hand-written (the app's own
model enum or struct, with its own cases and helpers) but whose JSON is Rust's: the emitter writes
`extension <Swift>: Codable` with `init(from:)` and `encode(to:)` that read and write serde's shape, so no Swift
file spells the wire by hand. Each entry:

- `swift`: the hand-written type (`SidebarRowKey`);
- `payloads` (enums): a variant's associated value types when they are not the Rust type's Swift name
  (`{"Group": ["GroupID"]}`);
- `fields` (structs): a field's Swift type when it is not the Rust type's (`{"group": "GroupID?"}`); the struct
  needs an init whose labels are the fields' Swift names in Rust's order.

A Rust type a payload or field names resolves to another `codable` entry's `swift`, else the file's `names`. The
file's `string_ids` are Swift wrappers of one `rawValue: String` (`GroupID`) that Rust sends as the bare string.

Shapes, as serde writes them with its defaults:
- an enum with only unit variants: its variant names as strings (`"needs_you"`);
- an externally tagged enum: a unit variant as its name, a newtype variant as `{"name": value}`, a tuple variant
  as `{"name": [a, b]}`; a struct variant, `tag`, `content` or `untagged` raise BindingError;
- a struct: its fields by serde name, an Option written only when set.
An unknown variant fails to decode. The Swift switch over `self` is exhaustive, so a Swift case Rust lacks fails the
build, never the wire.
"""

from __future__ import annotations

from typing import Any, Callable

from .emit import BindingError, camel, ident, rename
from .rust_types import Item, Variant


class CodableEmitter:
    def __init__(self, items: dict[str, Item], bindings: dict[str, Any], swift_type: Callable[[str, str], str]):
        self.items = items
        self.entries: dict[str, dict[str, Any]] = bindings.get("codable", {})
        self.string_ids: set[str] = set(bindings.get("string_ids", []))
        self.fallback = swift_type
        self.by_name: dict[str, str] = {}
        for key, options in self.entries.items():
            if key not in items:
                raise BindingError(f"codable {key}: no such struct or enum in the crate")
            if not options.get("swift"):
                raise BindingError(f"codable {key}: `swift` must name the hand-written type")
            self.by_name[items[key].name] = options["swift"]

    # Types

    def swift(self, rust: str, context: str) -> str:
        """`rust` as Swift, a codable entry's own type first."""
        rust = rust.strip()
        if rust.startswith("Option<") and rust.endswith(">"):
            inner = self.swift(rust[len("Option<"):-1], context)
            return inner if inner.endswith("?") else f"{inner}?"
        if rust.startswith("Box<") and rust.endswith(">"):
            return self.swift(rust[len("Box<"):-1], context)
        bare = rust.split("::")[-1]
        if bare in self.by_name:
            return self.by_name[bare]
        return self.fallback(rust, context)

    def decode(self, swift: str, call: tuple[str, str]) -> str:
        """The expression (no `try`) that decodes `swift` with `call`: (`container.decode`, `, forKey: .k`)."""
        optional = swift.endswith("?")
        base = swift.rstrip("?")
        verb, args = call
        if base in self.string_ids:
            if optional:
                return f"{verb}IfPresent(String.self{args}).map({base}.init)"
            return f"{base}({verb}(String.self{args}))"
        return f"{verb}{'IfPresent' if optional else ''}({base}.self{args})"

    def value(self, swift: str, name: str) -> str:
        """`name` as it goes on the wire."""
        base = swift.rstrip("?")
        if base in self.string_ids:
            return f"{name}{'?' if swift.endswith('?') else ''}.rawValue"
        return name

    # Rendering

    def render(self) -> list[str]:
        return [self.render_entry(key) for key in self.entries]

    def render_entry(self, key: str) -> str:
        item = self.items[key]
        options = self.entries[key]
        for attribute in ("untagged", "tag", "content", "from", "into", "try_from", "transparent", "remote", "flatten"):
            if attribute in item.attrs.serde:
                raise BindingError(f"codable {key}: #[serde({attribute})] is not supported")
        access = options.get("access", "public")
        member = "public " if access == "public" else ""
        head = [f"/// `{key}`'s serde wire for the hand-written `{options['swift']}`.",
                f"nonisolated extension {options['swift']}: Codable {{"]
        if item.kind == "struct":
            body = self.render_struct(key, item, options, member)
        elif all(variant.kind == "unit" for variant in item.variants):
            body = self.render_names(key, item, member)
        else:
            body = self.render_external(key, item, options, member)
        return "\n".join([*head, *body, "}"])

    def variant_wire(self, item: Item, variant: Variant) -> str:
        if isinstance(variant.attrs.serde.get("rename"), str):
            return variant.attrs.serde["rename"]
        return rename(variant.name, item.attrs.serde.get("rename_all"), variant=True)

    def unknown(self, what: str) -> str:
        return (f'throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, '
                f'debugDescription: "{what} \\({"name"})"))')

    def render_names(self, key: str, item: Item, member: str) -> list[str]:
        cases = [(camel(v.name), self.variant_wire(item, v)) for v in item.variants]
        lines = [f"    {member}init(from decoder: any Decoder) throws {{",
                 "        let name = try decoder.singleValueContainer().decode(String.self)",
                 "        switch name {"]
        lines += [f'        case "{wire}": self = .{ident(swift)}' for swift, wire in cases]
        lines += [f"        default: {self.unknown(item.name)}", "        }", "    }", "",
                  f"    {member}func encode(to encoder: any Encoder) throws {{",
                  "        var container = encoder.singleValueContainer()",
                  "        switch self {"]
        lines += [f'        case .{ident(swift)}: try container.encode("{wire}")' for swift, wire in cases]
        lines += ["        }", "    }"]
        return lines

    def render_external(self, key: str, item: Item, options: dict[str, Any], member: str) -> list[str]:
        payloads: dict[str, list[str]] = options.get("payloads", {})
        units: list[tuple[str, str]] = []
        data: list[tuple[str, str, list[str]]] = []  # swift case, wire name, payload Swift types
        for variant in item.variants:
            swift, wire = camel(variant.name), self.variant_wire(item, variant)
            if variant.kind == "unit":
                units.append((swift, wire))
            elif variant.kind == "tuple":
                types = payloads.get(variant.name) or [self.swift(f.type, f"{key}::{variant.name}") for f in variant.fields]
                if len(types) != len(variant.fields):
                    raise BindingError(f"codable {key}::{variant.name}: `payloads` names {len(types)} of {len(variant.fields)} values")
                data.append((swift, wire, types))
            else:
                raise BindingError(f"codable {key}::{variant.name}: a struct variant is not supported")
        keys = ", ".join(ident(s) if s == w else f'{ident(s)} = "{w}"' for s, w, _ in data)
        lines = [f"    private enum CodingKeys: String, CodingKey {{ case {keys} }}", "",
                 f"    {member}init(from decoder: any Decoder) throws {{"]
        if units:
            lines += ["        if let name = try? decoder.singleValueContainer().decode(String.self) {",
                      "            switch name {"]
            lines += [f'            case "{wire}": self = .{ident(swift)}' for swift, wire in units]
            lines += [f"            default: {self.unknown(item.name)}", "            }", "            return", "        }"]
        lines += ["        let container = try decoder.container(keyedBy: CodingKeys.self)",
                  "        guard let key = container.allKeys.first, container.allKeys.count == 1 else {",
                  f'            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "{item.name}: one tag"))',
                  "        }",
                  "        switch key {"]
        for swift, _, types in data:
            if len(types) == 1:
                lines.append(f"        case .{ident(swift)}: self = try .{ident(swift)}({self.decode(types[0], ('container.decode', f', forKey: .{ident(swift)}'))})")
                continue
            values = ", ".join(self.decode(t, ("values.decode", "")) for t in types)
            lines += [f"        case .{ident(swift)}:",
                      f"            var values = try container.nestedUnkeyedContainer(forKey: .{ident(swift)})",
                      f"            self = try .{ident(swift)}({values})"]
        lines += ["        }", "    }", "", f"    {member}func encode(to encoder: any Encoder) throws {{", "        switch self {"]
        for swift, wire in units:
            lines += [f"        case .{ident(swift)}:", "            var container = encoder.singleValueContainer()",
                      f'            try container.encode("{wire}")']
        for swift, _, types in data:
            names = [f"value{index}" for index in range(len(types))]
            lines += [f"        case let .{ident(swift)}({', '.join(names)}):",
                      "            var container = encoder.container(keyedBy: CodingKeys.self)"]
            if len(types) == 1:
                lines.append(f"            try container.encode({self.value(types[0], names[0])}, forKey: .{ident(swift)})")
                continue
            lines.append(f"            var values = container.nestedUnkeyedContainer(forKey: .{ident(swift)})")
            lines += [f"            try values.encode({self.value(t, n)})" for t, n in zip(types, names)]
        lines += ["        }", "    }"]
        return lines

    def render_struct(self, key: str, item: Item, options: dict[str, Any], member: str) -> list[str]:
        if item.tuple:
            raise BindingError(f"codable {key}: a tuple or unit struct is not supported")
        bound: dict[str, str] = options.get("fields", {})
        fields = []
        for field in item.fields:
            serde = field.attrs.serde
            if "flatten" in serde or serde.get("skip") is True:
                raise BindingError(f"codable {key}.{field.name}: flatten and skip are not supported")
            wire = serde["rename"] if isinstance(serde.get("rename"), str) else rename(field.name, item.attrs.serde.get("rename_all"), variant=False)
            fields.append((camel(field.name), wire, bound.get(field.name) or self.swift(field.type, f"{key}.{field.name}")))
        keys = ", ".join(ident(s) if s == w else f'{ident(s)} = "{w}"' for s, w, _ in fields)
        args = ", ".join(f"{s}: {self.decode(t, ('container.decode', f', forKey: .{ident(s)}'))}" for s, _, t in fields)
        lines = [f"    private enum CodingKeys: String, CodingKey {{ case {keys} }}", "",
                 f"    {member}init(from decoder: any Decoder) throws {{",
                 "        let container = try decoder.container(keyedBy: CodingKeys.self)",
                 f"        try self.init({args})", "    }", "",
                 f"    {member}func encode(to encoder: any Encoder) throws {{",
                 "        var container = encoder.container(keyedBy: CodingKeys.self)"]
        for s, _, t in fields:
            verb = "encodeIfPresent" if t.endswith("?") else "encode"
            lines.append(f"        try container.{verb}({self.value(t, ident(s))}, forKey: .{ident(s)})")
        lines += ["    }"]
        return lines
