"""The Swift FFI emitter: app wire types generated from the Rust rule crates' serde types (codegen/swift_ffi)."""

from __future__ import annotations

import tempfile
import unittest
from pathlib import Path

from codegen.swift_ffi import generate
from codegen.swift_ffi.emit import HEADER_MARK, BindingError, Emitter
from codegen.swift_ffi.rust_types import read_crate

CODEGEN = Path(__file__).resolve().parents[1]
REPO = CODEGEN.parents[2]

RUST = '''
/// What a close reads.
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase", default)]
pub struct Facts {
    /// The tab's kind, with a comma, in its doc.
    pub tab_kind: String,
    pub url: Option<String>,
    #[serde(rename = "ids")]
    pub tab_ids: Vec<u64>,
}

#[derive(Debug, Serialize, Deserialize, PartialEq)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum Warning {
    Agent { name: Option<String> },
    Programs { programs: Vec<String>, unanswered: Vec<String> },
    Quiet,
}

#[derive(Debug, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub enum Fit {
    Fill,
    NativeSize,
    #[serde(other)]
    Unknown,
}

#[derive(Serialize)]
pub struct Wrapped(pub u64);

#[derive(Serialize)]
pub struct Flat {
    #[serde(flatten)]
    pub inner: Facts,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Slot {
    Pinned,
    Machine(String),
    Folder(Slot, String),
    NeedsYou(Tier),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Tier {
    NeedsYou,
    CiFailing,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Fold {
    pub slot: Slot,
    pub group: Option<String>,
}

pub fn counted() -> u8 {
    1
}

/// What changed since `looked`; the app words it (a `;` in a doc is no item's end).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct Since {
    pub done: usize,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "rule", rename_all = "snake_case")]
pub enum Ask {
    Facts { facts: Facts },
}

#[cfg(test)]
mod tests {
    pub struct NotRead { pub a: u8 }
}
'''

OTHER = '''
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Facts {
    pub other: bool,
}
'''


def crate(tmp: Path) -> dict:
    src = tmp / "src"
    src.mkdir()
    (src / "close.rs").write_text(RUST, encoding="utf-8")
    return read_crate(src)


class RustReaderTests(unittest.TestCase):
    def test_reads_structs_enums_docs_and_serde_attributes(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            items = crate(Path(tmp))
        self.assertNotIn("close::NotRead", items)
        facts = items["close::Facts"]
        self.assertEqual([f.name for f in facts.fields], ["tab_kind", "url", "tab_ids"])
        self.assertEqual(facts.fields[0].attrs.docs, ["The tab's kind, with a comma, in its doc."])
        self.assertEqual(facts.attrs.serde, {"rename_all": "camelCase", "default": True})
        self.assertEqual(facts.fields[2].attrs.serde["rename"], "ids")
        warning = items["close::Warning"]
        self.assertEqual([(v.name, v.kind) for v in warning.variants], [("Agent", "struct"), ("Programs", "struct"), ("Quiet", "unit")])


    def test_a_semicolon_in_a_doc_keeps_the_items_docs_and_derives(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            since = crate(Path(tmp))["close::Since"]
        self.assertEqual(since.attrs.docs, ["What changed since `looked`; the app words it (a `;` in a doc is no item's end)."])
        self.assertTrue({"Serialize", "Deserialize", "PartialEq"} <= since.attrs.derives)


class EmitterTests(unittest.TestCase):
    def render(self, types: dict, **extra) -> str:
        with tempfile.TemporaryDirectory() as tmp:
            items = crate(Path(tmp))
        return Emitter(items, {"types": types, **extra}).render(list(types))

    def test_a_struct_keeps_rust_wire_names_and_optionality(self) -> None:
        out = self.render({"close::Facts": {"swift": "Rules.Facts", "init": True}})
        self.assertTrue(out.startswith(HEADER_MARK + "\n"))
        self.assertIn("extension Rules {", out)
        self.assertIn("public nonisolated struct Facts: Codable, Equatable, Sendable {", out)
        self.assertIn("public var tabKind: String", out)
        self.assertIn("public var url: String?", out)
        self.assertIn("public var tabIds: [UInt64]", out)
        self.assertIn('tabIds = "ids"', out)
        self.assertIn("/// The tab's kind, with a comma, in its doc.", out)

    def test_a_variants_field_resolves_its_own_modules_type_first(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            items = crate(Path(tmp))
            (Path(tmp) / "src" / "other.rs").write_text(OTHER, encoding="utf-8")
            items = read_crate(Path(tmp) / "src")
        types = {"close::Facts": {"swift": "Rules.Facts"}, "other::Facts": {"swift": "Other.Facts"},
                 "close::Ask": {"swift": "Rules.Ask"}}
        out = Emitter(items, {"types": types}).render(list(types))
        self.assertIn("case facts(facts: Rules.Facts)", out)

    def test_a_name_with_no_namespace_is_a_file_scope_type(self) -> None:
        out = self.render({"close::Facts": {"swift": "RustFacts", "access": "internal"}})
        self.assertNotIn("extension", out)
        self.assertIn("\nnonisolated struct RustFacts: Codable, Equatable, Sendable {\n", out)
        self.assertIn("\n    var tabKind: String = \"\"\n", out)
        with self.assertRaises(BindingError):
            self.render({"close::Facts": {"swift": "Rules."}})

    def test_hand_overrides_rename_and_retype_fields(self) -> None:
        out = self.render({"close::Facts": {
            "swift": "Rules.Facts", "init": "kind, url = nil",
            "fields": {"tab_kind": {"swift": "kind"}}, "omit": ["tab_ids"],
        }})
        self.assertIn("public var kind: String", out)
        self.assertIn('kind = "tabKind"', out)
        self.assertNotIn("tabIds", out)
        self.assertIn("public init(kind: String, url: String? = nil)", out)

    def test_an_init_spec_must_name_every_property(self) -> None:
        with self.assertRaises(BindingError):
            self.render({"close::Facts": {"swift": "Rules.Facts", "init": "tabKind"}})

    def test_an_internally_tagged_enum_decodes_its_tag(self) -> None:
        out = self.render({"close::Warning": {"swift": "Rules.Warning", "conforms": ["Decodable", "Equatable", "Sendable"]}})
        self.assertIn("case agent(name: String?)", out)
        self.assertIn('switch try container.decode(String.self, forKey: .kind)', out)
        self.assertIn('case "quiet": self = .quiet', out)
        self.assertIn("dataCorruptedError", out)

    def test_a_case_leaves_out_the_fields_the_app_does_not_read(self) -> None:
        decodes = {"swift": "Rules.Warning", "conforms": ["Decodable", "Equatable", "Sendable"]}
        out = self.render({"close::Warning": {**decodes, "cases": {"Programs": {"omit": ["unanswered"]}}}})
        self.assertIn("case programs(programs: [String])", out)
        self.assertNotIn("unanswered", out)
        with self.assertRaises(BindingError):  # a name that is no field of the case
            self.render({"close::Warning": {**decodes, "cases": {"Programs": {"omit": ["unread"]}}}})
        with self.assertRaises(BindingError):  # a label for the omitted field too
            self.render({"close::Warning": {**decodes, "cases": {"Programs": {"labels": ["programs", "unanswered"], "omit": ["unanswered"]}}}})
        with self.assertRaises(BindingError):  # the app encodes it, and Rust needs the field
            self.render({"close::Warning": {"swift": "Rules.Warning", "cases": {"Programs": {"omit": ["unanswered"]}}}})

    def test_a_string_enum_with_other_falls_back(self) -> None:
        out = self.render({"close::Fit": {"swift": "Rules.Fit"}})
        self.assertIn('case nativeSize', out)
        self.assertIn(".unknown", out)

    def test_shapes_the_emitter_cannot_express_fail_closed(self) -> None:
        for key in ("close::Wrapped", "close::Flat"):
            with self.subTest(key), self.assertRaises(BindingError):
                self.render({key: {"swift": f"Rules.{key.split('::')[1]}"}})


class CodableTests(unittest.TestCase):
    def render(self, codable: dict) -> str:
        from codegen.swift_ffi.codable import CodableEmitter
        with tempfile.TemporaryDirectory() as tmp:
            items = crate(Path(tmp))
        bindings = {"types": {}, "codable": codable, "string_ids": ["GroupID", "MachineID"]}
        return "\n".join(CodableEmitter(items, bindings, Emitter(items, bindings).swift_type).render())

    def test_an_externally_tagged_enum_reads_units_newtypes_and_tuples(self) -> None:
        out = self.render({
            "close::Slot": {"swift": "SlotID", "payloads": {"Machine": ["MachineID"]}},
            "close::Tier": {"swift": "TierKind"},
            "close::Fold": {"swift": "FoldID", "fields": {"group": "GroupID?"}},
        })
        self.assertIn("nonisolated extension SlotID: Codable {", out)
        self.assertIn('case "pinned": self = .pinned', out)
        self.assertIn("case machine, folder, needsYou = \"needs_you\"", out)
        self.assertIn("self = try .machine(MachineID(container.decode(String.self, forKey: .machine)))", out)
        self.assertIn("self = try .folder(values.decode(SlotID.self), values.decode(String.self))", out)
        self.assertIn("self = try .needsYou(container.decode(TierKind.self, forKey: .needsYou))", out)
        self.assertIn("try container.encode(value0.rawValue, forKey: .machine)", out)
        self.assertIn('case "ci_failing": self = .ciFailing', out)
        self.assertIn("group: container.decodeIfPresent(String.self, forKey: .group).map(GroupID.init)", out)
        self.assertIn("try container.encodeIfPresent(group?.rawValue, forKey: .group)", out)

    def test_shapes_it_cannot_express_fail_closed(self) -> None:
        for key in ("close::Warning", "close::Wrapped", "close::Flat", "close::Missing"):
            with self.subTest(key), self.assertRaises(BindingError):
                self.render({key: {"swift": "X"}})


class GenerateTests(unittest.TestCase):
    def test_every_bindings_file_generates_and_none_is_still_hand_written(self) -> None:
        self.assertEqual(generate.main(["--check"]), 0)

    def test_out_refuses_a_sources_folder(self) -> None:
        with self.assertRaises(BindingError):
            generate.check_out_folder(REPO / "Packages/macOS/CmuxNext/Sources/CmuxNextWindowRules", REPO)

    def test_write_refuses_to_replace_a_hand_written_file(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            (Path(tmp) / "X.generated.swift").write_text("struct Hand {}\n", encoding="utf-8")
            with self.assertRaises(BindingError):
                generate.write("X.generated.swift", HEADER_MARK + "\n", Path(tmp))

    def test_hand_written_declarations_nest_by_extension(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            (Path(tmp) / "A.swift").write_text(
                "extension Rules {\n    // struct Commented {}\n    public struct Facts {\n        enum Inner {}\n"
                "        func f() { struct Local {} }\n    }\n}\n", encoding="utf-8")
            found = generate.hand_written_declarations(Path(tmp))
        self.assertEqual(sorted(found), ["Rules.Facts", "Rules.Facts.Inner"])



class MethodTests(unittest.TestCase):
    """The WindowRules op methods: read from the FFI's dispatch arms, emitted beside the types."""

    def rendered(self) -> str:
        return generate.render(generate.load_bindings(generate.HERE / "window_rules.json"), REPO)

    def test_a_facts_method_takes_the_crate_fns_argument_and_reply(self) -> None:
        self.assertIn(
            "    public func browserOpen(_ facts: WindowRules.BrowserOpenFacts) -> WindowRules.BrowserOpen? {\n"
            '        call("window_tabs_browser_open", facts, as: WindowRules.BrowserOpen.self)\n    }', self.rendered())

    def test_labeled_args_build_the_request_from_the_arms_struct(self) -> None:
        text = self.rendered()
        self.assertIn("public func tabByNumber(_ number: Int, count: Int) -> Int? {\n"
                      "        struct Request: Encodable { var number: Int, count: Int }\n"
                      "        struct Reply: Decodable { var index: Int? }\n", text)
        self.assertIn("-> SpaceDelete {", text)
        self.assertIn("as: SpaceDelete.self) ?? .runs", text)

    def test_a_bare_value_arm_takes_typed_args_and_a_facts_type(self) -> None:
        text = self.rendered()
        self.assertIn("public func bulkClose(_ id: String) -> BulkClose? {\n"
                      "        struct Request: Encodable { var id: String }\n", text)
        self.assertIn('    public func closePrompt(_ facts: CloseFacts) -> ClosePrompt? {\n'
                      '        struct Reply: Decodable { var prompt: ClosePrompt? }\n'
                      '        return call("window_workspace_close_prompt", facts, as: Reply.self)?.prompt\n', text)
        bindings = generate.load_bindings(generate.HERE / "window_rules.json")
        bindings["methods"] = {"bulkClose": {"op": "window_workspace_bulk_close", "args": "_ id", "reply": "BulkClose"}}
        with self.assertRaises(BindingError):
            generate.render(bindings, REPO)

    def test_an_unknown_op_or_field_fails(self) -> None:
        bindings = generate.load_bindings(generate.HERE / "window_rules.json")
        bindings["methods"] = {"nope": {"op": "window_no_such_op"}}
        with self.assertRaises(BindingError):
            generate.render(bindings, REPO)
        bindings["methods"] = {"tabByNumber": {"op": "window_tabs_by_number", "args": "missing", "reply": "Int"}}
        with self.assertRaises(BindingError):
            generate.render(bindings, REPO)

    def test_hand_written_functions_are_the_extensions_top_level_methods(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            (Path(tmp) / "A.swift").write_text(
                "extension WindowRules {\n    public func pipRow(_ f: F) -> R? {\n        func local() {}\n    }\n"
                "    // func commented()\n    struct S { func inner() {} }\n}\nextension Other { func pipPage() {} }\n",
                encoding="utf-8")
            found = generate.hand_written_functions(Path(tmp))
        self.assertEqual(sorted(found), ["pipRow"])


if __name__ == "__main__":
    unittest.main()
