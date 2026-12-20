import os
import shutil
import multiprocessing
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path


_FORK_CLASSES = {}
_FORK_METHODS = []
_FORK_RESULTS = {}
_FORK_STARTED = False


def _usable_cpus():
    try:
        return max(1, len(os.sched_getaffinity(0)))
    except (AttributeError, OSError):
        return max(1, os.cpu_count() or 1)


def _fork_case(cls_name):
    def decorator(fn):
        _FORK_METHODS.append((cls_name, fn.__name__))

        def wrapper(self):
            if not getattr(self, "_running_in_pool", False):
                key = (cls_name, fn.__name__)
                if key in _FORK_RESULTS:
                    outcome = _FORK_RESULTS[key]
                    if outcome is None:
                        return
                    kind, detail = outcome
                    if kind == "skip":
                        self.skipTest(detail)
                    self.fail(detail)
            return fn(self)

        wrapper.__name__ = fn.__name__
        wrapper.__qualname__ = fn.__qualname__
        wrapper.__doc__ = fn.__doc__
        return wrapper

    return decorator


def _run_fork_case(item):
    cls_name, method_name = item
    cls = _FORK_CLASSES[cls_name]
    inst = cls(methodName=method_name)
    inst._running_in_pool = True
    res = unittest.TestResult()
    inst.run(res)
    if res.skipped:
        return item, ("skip", res.skipped[0][1])
    problems = [f"{test}\n{tb}" for test, tb in (*res.failures, *res.errors)]
    if problems:
        return item, ("fail", "\n".join(problems))
    return item, None


def _ensure_fork_pool():
    global _FORK_STARTED
    if _FORK_STARTED or not _FORK_METHODS or sys.platform == "win32" or threading.active_count() != 1:
        return
    workers = min(len(_FORK_METHODS), _usable_cpus())
    if workers <= 1:
        return
    _FORK_STARTED = True
    try:
        ctx = multiprocessing.get_context("fork")
        pool = ctx.Pool(processes=workers)
        try:
            results = pool.map(_run_fork_case, _FORK_METHODS)
        except BaseException:
            pool.terminate()
            pool.join()
            raise
        else:
            pool.close()
            pool.join()
    except (OSError, ValueError):
        return
    for key, outcome in results:
        _FORK_RESULTS[key] = outcome


class NamespaceLintTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if cls is NamespaceLintTests:
            _ensure_fork_pool()

    def lint(self, source, ratchet=None, update=False, fix=False, files_from=None, others=None):
        root = Path(__file__).resolve().parents[2]
        with tempfile.TemporaryDirectory() as temporary:
            checkout = Path(temporary)
            scripts = checkout / 'scripts'
            scripts.mkdir()
            for name in ('lint-ios-package-conventions.sh', 'swift_source_mask.py', 'lint_swift_namespaces.py'):
                path = root / 'scripts' / name
                if path.exists():
                    shutil.copy2(path, scripts / name)
            package = checkout / 'Packages/iOS/CmuxMobileFixture/Sources/Fixture'
            package.mkdir(parents=True)
            (package / 'Fixture.swift').write_text(source)
            for relative, text in (others or {}).items():
                (checkout / relative).parent.mkdir(parents=True, exist_ok=True)
                (checkout / relative).write_text(text)
            ratchet_path = scripts / 'lint-namespace-types-ratchet.txt'
            if ratchet is not None:
                ratchet_path.write_text(''.join(f'{entry}\n' for entry in ratchet))
            env = dict(os.environ)
            env.pop('NAMESPACE_RATCHET_UPDATE', None)
            if update:
                env['NAMESPACE_RATCHET_UPDATE'] = '1'
            args = ['bash', str(scripts / 'lint-ios-package-conventions.sh')]
            if fix:
                args.append('--namespace-fix')
            if files_from is not None:
                files_list = checkout / 'changed-files.txt'
                files_list.write_text(''.join(f'{entry}\n' for entry in files_from))
                args.extend(['--files-from', str(files_list)])
            result = subprocess.run(
                args,
                text=True, capture_output=True, timeout=30, env=env,
            )
            result.ratchet = ratchet_path.read_text() if ratchet_path.exists() else None
            result.fixed_source = (package / 'Fixture.swift').read_text()
            result.others = {relative: (checkout / relative).read_text() for relative in (others or {})}
            return result

    @_fork_case("NamespaceLintTests")
    def test_braces_in_strings_and_comments_do_not_hide_instance_members(self):
        result = self.lint('''public struct Resolver {
    public static let delimiters = ["}", "{"]
    /* nested comment: /* } */ } */
    public let root: String
    public init(root: String) { self.root = root }
    public func resolve() -> String { root }
}
''')
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    @_fork_case("NamespaceLintTests")
    def test_unscoped_lint_still_recurses_into_package_sources(self):
        result = self.lint('''import Combine
public struct UsesCombine {
    public let value = 1
}
''')
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn('combine', result.stdout)

    @_fork_case("NamespaceLintTests")
    def test_cases_in_comments_and_strings_do_not_hide_namespace_enum(self):
        result = self.lint('''public enum HiddenNamespace {
    // case imaginary
    public static let text = """
    case alsoImaginary
    """
    public static func value() -> Int { 1 }
}
''')
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn('namespace-enum', result.stdout)
        self.assertIn('namespace-type', result.stdout)

    @_fork_case("NamespaceLintTests")
    def test_real_cases_and_value_factories_remain_allowed(self):
        result = self.lint('''public enum Choice {
    case first, second
    public static func preferred() -> Self { .first }
}
public struct Value {
    public let number: Int
    public static func one() -> Self { Self(number: 1) }
}
''')
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    @_fork_case("NamespaceLintTests")
    def test_nested_literals_inside_interpolation_preserve_type_boundaries(self):
        result = self.lint(r'''public struct Resolver {
    public static let marker = "\(String(describing: "}"))"
    public let root: String
    public init(root: String) { self.root = root }
}
''')
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)


    NAMESPACE = '''public nonisolated struct Tunables {
    public static let speed = 1
}
'''
    FIXTURE_KEY = 'Packages/iOS/CmuxMobileFixture/Sources/Fixture/Fixture.swift:Tunables'

    @_fork_case("NamespaceLintTests")
    def test_modifiers_in_any_order_do_not_hide_a_namespace_type(self):
        for head in ('public nonisolated struct', 'nonisolated public struct', '@MainActor public final class'):
            with self.subTest(head=head):
                result = self.lint(self.NAMESPACE.replace('public nonisolated struct', head))
                self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
                self.assertIn('namespace-type', result.stdout)

    @_fork_case("NamespaceLintTests")
    def test_a_ratchet_entry_grandfathers_its_type(self):
        result = self.lint(self.NAMESPACE, ratchet=[self.FIXTURE_KEY])
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    @_fork_case("NamespaceLintTests")
    def test_a_fixed_type_left_in_the_ratchet_fails_as_stale(self):
        fixed = '''public struct Tunables {
    public let speed = 1
    public init() {}
}
'''
        result = self.lint(fixed, ratchet=[self.FIXTURE_KEY])
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn('namespace-ratchet-stale', result.stdout)

    @_fork_case("NamespaceLintTests")
    def test_updating_the_ratchet_only_drops_entries(self):
        result = self.lint(self.NAMESPACE, ratchet=['Packages/Gone.swift:Gone'], update=True)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn('namespace-type', result.stdout)
        entries = [line for line in result.ratchet.splitlines() if line and not line.startswith('#')]
        self.assertEqual(entries, [])

    @_fork_case("NamespaceLintTests")
    def test_updating_seeds_a_missing_ratchet(self):
        result = self.lint(self.NAMESPACE, update=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn(self.FIXTURE_KEY, result.ratchet)

    @_fork_case("NamespaceLintTests")
    def test_fix_converts_a_namespace_enum_and_adds_explicit_initializer(self):
        source = '''public nonisolated enum Policy {
    public static let enabled = true
}
'''
        result = self.lint(source, fix=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn('public nonisolated struct Policy {', result.fixed_source)
        self.assertIn('public nonisolated init() {}', result.fixed_source)

    @_fork_case("NamespaceLintTests")
    def test_fix_rewrites_enum_imports_of_a_converted_enum(self):
        # 8f33d7030: the base autofix turned LaunchPriorChat into a struct and left AgentPaneView's
        # `import enum CmuxNextControl.LaunchPriorChat`, so the package stopped compiling.
        source = '''public nonisolated enum Policy {
    public static let enabled = true
}
'''
        user = 'Packages/iOS/CmuxMobileFixture/Sources/User/User.swift'
        test = 'Packages/iOS/CmuxMobileFixture/Tests/FixtureTests/PolicyTests.swift'
        other = 'Packages/iOS/CmuxMobileFixture/Sources/Other/Other.swift'
        result = self.lint(source, fix=True, others={
            user: 'import enum Fixture.Policy\npublic import enum Fixture.PolicyKind\n',
            test: '@testable import enum Fixture.Policy\n',
            other: 'import enum Elsewhere.Policy\n',
        })
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn('public nonisolated struct Policy {', result.fixed_source)
        self.assertEqual(result.others[user], 'import struct Fixture.Policy\npublic import enum Fixture.PolicyKind\n')
        self.assertEqual(result.others[test], '@testable import struct Fixture.Policy\n')
        self.assertEqual(result.others[other], 'import enum Elsewhere.Policy\n')

    @_fork_case("NamespaceLintTests")
    def test_fix_leaves_imports_of_a_top_level_enum_when_it_converts_a_nested_one(self):
        # Review F1 of #45122: converting Owner.Policy must not rewrite `import enum Fixture.Policy`.
        source = '''public struct Owner {
    public let id: Int
    public nonisolated enum Policy {
        public static let enabled = true
    }
}
public enum Policy {
    case on, off
}
'''
        user = 'Packages/iOS/CmuxMobileFixture/Sources/User/User.swift'
        result = self.lint(source, fix=True, others={user: 'import enum Fixture.Policy\n'})
        self.assertIn('public nonisolated struct Policy {', result.fixed_source)
        self.assertEqual(result.others[user], 'import enum Fixture.Policy\n')


    @_fork_case("NamespaceLintTests")
    def test_fix_does_not_change_class_or_actor_semantics(self):
        for kind in ("class", "actor"):
            with self.subTest(kind=kind):
                source = f"""public {kind} Policy {{
    public static let enabled = true
}}
"""
                result = self.lint(source, fix=True)
                self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
                self.assertIn("manual conversion", result.stdout)
                self.assertEqual(result.fixed_source, source)

    @_fork_case("NamespaceLintTests")
    def test_fix_adds_an_initializer_to_an_all_static_struct_and_is_idempotent(self):
        source = '''public package struct Policy {
    public static let enabled = true
}
'''.replace('public package', 'package')
        result = self.lint(source, fix=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn('package init() {}', result.fixed_source)

    @_fork_case("NamespaceLintTests")
    def test_fix_adds_no_second_initializer_to_a_type_that_declares_one(self):
        # 2081d2319a4: the autofix added `public init() {}` next to an existing `private init() {}`
        # (DaemonCapabilities) and the package stopped compiling.
        cases = {
            'struct with a private init': '''public struct Catalog: Sendable {
    /// No instances.
    private init() {}

    public static let required = ["a"]
}
''',
            'enum with a private init': '''public enum Catalog {
    private init() {}
    public static let required = ["a"]
}
''',
            'struct whose private init is in an extension': '''public struct Catalog {
    public static let required = ["a"]
}

extension Catalog {
    private init() {}
}
''',
        }
        for label, source in cases.items():
            with self.subTest(label):
                result = self.lint(source, fix=True)
                self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
                self.assertIn('already declares an init', result.stdout)
                self.assertEqual(result.fixed_source, source)

    @_fork_case("NamespaceLintTests")
    def test_files_from_limits_the_namespace_fix_to_edited_files(self):
        source = '''public enum Policy {
    public static let enabled = true
}
'''
        result = self.lint(source, fix=True, files_from=[
            'Packages/iOS/CmuxMobileFixture/Sources/Fixture/Fixture.swift',
        ])
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn('public struct Policy {', result.fixed_source)


    @_fork_case("NamespaceLintTests")
    def test_files_from_leaves_a_changed_macos_package_file_to_its_own_checks(self):
        result = self.lint('public struct Fine {\n    public let value = 1\n}\n', files_from=[
            'Packages/macOS/CmuxNext/Sources/CmuxNextDesign/DesignSettings.swift',
        ], others={
            'Packages/macOS/CmuxNext/Sources/CmuxNextDesign/DesignSettings.swift':
                'public final class DesignSettings {\n    public static let shared = DesignSettings()\n    public var size = 1\n}\n',
        })
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertNotIn('DesignSettings.swift', result.stdout)

    @_fork_case("NamespaceLintTests")
    def test_files_from_still_judges_a_changed_ios_file(self):
        result = self.lint('public final class Store {\n    public static let shared = Store()\n    public var size = 1\n}\n', files_from=[
            'Packages/iOS/CmuxMobileFixture/Sources/Fixture/Fixture.swift',
        ])
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn('Fixture.swift', result.stdout)


_FORK_CLASSES["NamespaceLintTests"] = NamespaceLintTests


if __name__ == '__main__':
    unittest.main()
