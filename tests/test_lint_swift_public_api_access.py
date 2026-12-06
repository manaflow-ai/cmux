"""scripts/lint-swift-public-api-access.py: the compile-free catch for "cannot be declared public because its
parameter/result uses an internal type" (Leo, 2026-12-05: "we should be able to ... make/get a linter of sorts that
can catch-all on these without even needing to compile")."""
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[1] / "scripts" / "lint-swift-public-api-access.py"


def run(files: dict[str, str]):
    with tempfile.TemporaryDirectory() as d:
        for rel, body in files.items():
            p = Path(d) / "Packages/X/Sources/Tgt" / rel
            p.parent.mkdir(parents=True, exist_ok=True)
            p.write_text(body)
        r = subprocess.run([sys.executable, "-I", str(SCRIPT), d], capture_output=True, text=True)
        return r.returncode, r.stdout


class LintSwiftPublicApiAccess(unittest.TestCase):
    def test_public_func_with_internal_param_and_result_fails(self):
        rc, out = run({
            "A.swift": "struct Hidden {}\nenum Plan {}\n",
            "B.swift": "public final class C {\n    public func f(_ h: Hidden) {}\n"
                       "    public func g(a: Int,\n                  b: Int) -> Plan { fatalError() }\n}\n",
        })
        self.assertEqual(rc, 1, out)
        self.assertIn("B.swift:2:", out)
        self.assertIn("B.swift:3:", out)
        self.assertIn("Hidden", out)
        self.assertIn("Plan", out)

    def test_public_types_nested_names_generics_and_ignore_pass(self):
        rc, out = run({
            "A.swift": "public struct Open {}\nstruct Hidden {}\nenum Outer { struct State {} }\n"
                       "struct State {}\n",
            "B.swift": "public final class C<Hidden> {\n    public func f(_ o: Open, _ h: Hidden) {}\n"
                       "    public let state: State\n"  # State is also nested elsewhere: ambiguous, skipped
                       "    public func z(_ h: Hidden) {} // access-lint: ignore\n"
                       "    func internalOk(_ h: Hidden) {}\n}\n",
        })
        self.assertEqual(rc, 0, out)

    def test_stored_property_only_reads_its_own_line(self):
        rc, out = run({
            "A.swift": "struct Hidden {}\n",
            "B.swift": "public struct S {\n    public let port: Int\n    var h: Hidden\n}\n",
        })
        self.assertEqual(rc, 0, out)

    def test_public_member_of_an_internal_type_passes(self):
        # Swift caps a member's access at its type's: public lets in internal structs compile (cmux#74798's red).
        rc, out = run({
            "A.swift": "struct Hidden {}\n",
            "B.swift": "struct Inner {\n    public let h: Hidden\n}\n"
                       "extension Hidden {\n    public init(h: Hidden) { self = h }\n}\n",
        })
        self.assertEqual(rc, 0, out)

    def test_a_module_qualified_name_is_another_modules_type(self):
        rc, out = run({
            "A.swift": "struct Message {}\n",
            "B.swift": "public struct P {\n    public init(m: [Other.Message]) {}\n}\n",
        })
        self.assertEqual(rc, 0, out)

    def test_public_member_of_a_public_type_still_fails(self):
        rc, out = run({
            "A.swift": "struct Hidden {}\n",
            "B.swift": "public struct P {\n    struct Inner {}\n    public let h: Hidden\n}\n",
        })
        self.assertEqual(rc, 1, out)
        self.assertIn("B.swift:3:", out)


if __name__ == "__main__":
    unittest.main()
