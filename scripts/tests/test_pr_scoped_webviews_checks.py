"""ui-rules and gallery coverage on a pull request's merge commit
(webviews/test/support/prScope.ts): a finding already on the base branch is
printed as a warning, but only the PR that adds it, touches its file or
changes its list line goes red."""
# tests/git_fixture_env.py, loaded by path (`python3 -I` puts no script folder on sys.path): it drops inherited
# GIT_DIR / GIT_INDEX_FILE / GIT_CONFIG redirects and turns off git's background maintenance in temp repos.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), '..', '..', 'tests', "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)
import os
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
WEBVIEWS = ROOT / 'webviews'
SWIFT = 'Packages/macOS/CmuxNext/Sources'
UI_RULES = 'test/ui-rules.test.ts'
COVERAGE = 'test/gallery-coverage.test.ts'
RAW_KEYS = 'export function RawKeys() {\n  return <div onKeyDown={() => undefined} />;\n}\n'
ORPHAN = 'export function Orphan() {\n  return <div />;\n}\n'
CLEAN = 'export const clean = 1;\n'


IMPORT = re.compile(r'''(?:\bfrom|\bimport\(?)\s*["'](\.\.?/[^"']+)["']''')


def outside_imports():
    """OUTSIDE plus every repo folder (two levels: cmux-tui/crates) a tracked webviews file imports by a relative
    path that leaves webviews/. The hand-kept list missed CalendarWidget.gallery.tsx's
    first-party-apps/widget-calendar/preview/scenes.json (#47735) until #49071, and every test here failed with it;
    it still misses cmux-tui/crates, cmux-tui/spec and config/vite-plus."""
    listed = subprocess.run(['git', 'ls-files', '-z', '--', 'webviews/'], cwd=ROOT, check=True,
                            capture_output=True).stdout.decode().split('\0')
    found = set(OUTSIDE)
    for name in listed:
        if not name.endswith(('.ts', '.tsx', '.mts', '.mjs', '.js')) or not (ROOT / name).is_file():
            continue
        for target in IMPORT.findall((ROOT / name).read_text(errors='ignore')):
            rel = os.path.relpath(os.path.normpath(ROOT / Path(name).parent / target), ROOT)
            if rel.startswith(('webviews/', '..')):
                continue
            prefix = '/'.join(rel.split('/')[:2])
            # The Swift page descriptors are copied into the fixture's history, not linked.
            if not SWIFT.startswith(prefix) and (ROOT / prefix).exists():
                found.add(prefix)
    # A folder inside another listed one is linked with it.
    return sorted(p for p in found if not any(p != q and p.startswith(q + '/') for q in found))


def tracked_webviews_folders():
    """webviews' top-level folders git tracks (src, test, scripts, dev-server, ...), never node_modules or build output."""
    listed = subprocess.run(['git', 'ls-files', '-z', '--', 'webviews/'], cwd=ROOT, check=True,
                            capture_output=True).stdout.decode().split('\0')
    return sorted({parts[1] for parts in (p.split('/') for p in listed) if len(parts) > 2})


RELATIVE_IMPORT = re.compile(r"""(?:from|import)\s*\(?\s*["'](\.\.?/[^"']+)["']""")


def outside_import_roots():
    """The repo folders webviews' tracked sources import from outside webviews/ (schemas, web, Packages/Shared,
    first-party-apps, ...), read from the imports themselves, not a hand-kept list: CalendarWidget.gallery.tsx
    importing first-party-apps/widget-calendar (#47735) failed every coverage test here while the list lacked it.
    A root is the import's top folder, or its first two under Packages/ and design/ (Swift sources are copied apart)."""
    listed = subprocess.run(['git', 'ls-files', '-z', '--', 'webviews/*.ts', 'webviews/*.tsx', 'webviews/*.js',
                             'webviews/*.mjs'], cwd=ROOT, check=True, capture_output=True).stdout.decode().split('\0')
    roots = set()
    for name in filter(None, listed):
        try:
            source = (ROOT / name).read_text(errors='ignore')
        except OSError:
            continue
        for spec in RELATIVE_IMPORT.findall(source):
            target = os.path.normpath(os.path.join(os.path.dirname(name), spec)).split(os.sep)
            if target[0] in ('webviews', '..', '.') or len(target) < 2:
                continue
            root = '/'.join(target[:2] if target[0] in ('Packages', 'design') and len(target) > 2 else target[:1])
            # SWIFT's page descriptors are copied into the fixture (below), so a root holding them stays real.
            if (ROOT / root).exists() and not (SWIFT + '/').startswith(root + '/'):
                roots.add(root)
    return tuple(sorted(roots))


OUTSIDE = outside_import_roots()


class Checkout:
    """A copy of webviews (and the Swift page descriptors) whose HEAD is the merge commit GitHub builds.

    Built once per test class and reset between tests via `reset(base_files)` (hard-reset to the initial
    template commit + `git clean -fdq`), avoiding 16 full webviews copytrees, 16 Swift source scans, and
    16 full `git add -A` tree commits (~200 s of setup overhead per run).
    """

    def __init__(self, base_files=None):
        self.temporary = tempfile.TemporaryDirectory()
        self.path = Path(self.temporary.name)
        web = self.path / 'webviews'
        # Every tracked folder, not a hand-kept list: webviews/scripts/gallery/entries.ts imports
        # ../../dev-server/galleryHost (#46869), and a fixture without dev-server failed every test here.
        for name in tracked_webviews_folders():
            shutil.copytree(WEBVIEWS / name, web / name, ignore=shutil.ignore_patterns('node_modules'))
        for name in ('package.json', 'tsconfig.json'):
            if (WEBVIEWS / name).exists():
                shutil.copy2(WEBVIEWS / name, web / name)
        (web / 'node_modules').symlink_to(WEBVIEWS / 'node_modules')
        # webviews imports these (outside_imports); they stay outside the fixture's history.
        outside = outside_imports()
        for name in outside:
            (self.path / name).parent.mkdir(parents=True, exist_ok=True)
            (self.path / name).symlink_to(ROOT / name)
        for source in (ROOT / SWIFT).rglob('*.swift'):
            if 'PageDescriptor(' in source.read_text(errors='ignore'):
                target = self.path / source.relative_to(ROOT)
                target.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(source, target)
        (self.path / '.gitignore').write_text(''.join(f'/{name}\n' for name in outside) + 'node_modules\n')
        self.git('init', '-q', '-b', 'base')
        # This disposable repo is removed immediately after the test. Detached Git maintenance
        # must not keep writing .git/objects while TemporaryDirectory cleans it up.
        self.git('config', 'gc.auto', '0')
        self.git('config', 'maintenance.auto', 'false')
        self.git('add', '-A')
        self.git('commit', '-q', '-m', 'template')
        self._template_sha = self.git('rev-parse', 'HEAD').strip()
        if base_files is not None:
            self.commit(base_files, 'base')

    def git(self, *args):
        env = dict(os.environ, GIT_AUTHOR_NAME='t', GIT_AUTHOR_EMAIL='t@t', GIT_COMMITTER_NAME='t',
                   GIT_COMMITTER_EMAIL='t@t')
        return subprocess.run(['git', *args], cwd=self.path, env=env, check=True, text=True,
                              capture_output=True).stdout

    def reset(self, base_files):
        """Restore the clean template commit (keeping gitignored node_modules/outside symlinks) and commit base_files."""
        self.git('checkout', '-q', '-f', 'base')
        self.git('reset', '--hard', '-q', self._template_sha)
        subprocess.run(['git', 'branch', '-D', 'pr'], cwd=self.path, stdout=subprocess.DEVNULL,
                       stderr=subprocess.DEVNULL)
        self.git('clean', '-fdq')
        self.commit(base_files, 'base')

    def commit(self, files, message):
        for name, text in files.items():
            (self.path / name).parent.mkdir(parents=True, exist_ok=True)
            (self.path / name).write_text(text)
        if files:
            self.git('add', '--', *files.keys())
            self.git('commit', '-q', '-m', message)
        else:
            self.git('commit', '-q', '--allow-empty', '-m', message)

    def open_pr(self, files):
        self.git('checkout', '-q', '-b', 'pr')
        self.commit(files, 'pr')
        self.git('checkout', '-q', 'base')
        self.git('merge', '-q', '--no-ff', '-m', 'merge pr', 'pr')

    def run(self, test_file, scoped=True, style_guards=None):
        """The test file as ci-web.yml's react-apps-check runs it on a pull request."""
        env = dict(os.environ)
        env.pop('CMUX_PR_CHANGED_FILES', None)
        env.pop('CMUX_NEXT_STYLE_GUARDS', None)
        if style_guards:
            env['CMUX_NEXT_STYLE_GUARDS'] = style_guards
        if scoped:
            listed = self.path / 'pr-changed-files'
            listed.write_text(self.git('diff', '--name-only', '--no-renames', 'HEAD^1', 'HEAD'))
            env['CMUX_PR_CHANGED_FILES'] = str(listed)
        return subprocess.run(['bun', 'test', test_file], cwd=self.path / 'webviews', env=env, text=True,
                              capture_output=True, timeout=120)

    def close(self):
        self.temporary.cleanup()


class ScopedChecksTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls._shared_checkout = Checkout()

    @classmethod
    def tearDownClass(cls):
        cls._shared_checkout.close()

    def checkout(self, base_files, pr_files):
        self._shared_checkout.reset(base_files)
        self._shared_checkout.open_pr(pr_files)
        return self._shared_checkout

    def assertRun(self, result, owned, needle):
        output = result.stdout + result.stderr
        if owned:
            self.assertNotEqual(result.returncode, 0, output)
            self.assertNotIn(f'::warning title=On the base branch, not in this PR::{needle}', output)
        else:
            self.assertEqual(result.returncode, 0, output)
            self.assertIn(f'::warning title=On the base branch, not in this PR::{needle}', output)
        self.assertIn(needle, output)

    def test_ui_rules_base_finding_warns_on_an_unrelated_pr(self):
        checkout = self.checkout({'webviews/src/pages/zz/RawKeys.tsx': RAW_KEYS},
                                 {'webviews/src/pages/zz/clean.ts': CLEAN})
        self.assertRun(checkout.run(UI_RULES), False, 'pages/zz/RawKeys.tsx:2 key-handler')

    def test_ui_rules_pr_adding_a_finding_fails(self):
        checkout = self.checkout({'webviews/src/pages/zz/clean.ts': CLEAN},
                                 {'webviews/src/pages/zz/RawKeys.tsx': RAW_KEYS})
        self.assertRun(checkout.run(UI_RULES), True, 'pages/zz/RawKeys.tsx:2 key-handler')

    def test_ui_rules_pr_changing_the_rules_owns_every_finding(self):
        rules = (WEBVIEWS / 'test/ui-rules.ts').read_text() + '// edited\n'
        checkout = self.checkout({'webviews/src/pages/zz/RawKeys.tsx': RAW_KEYS},
                                 {'webviews/test/ui-rules.ts': rules})
        self.assertRun(checkout.run(UI_RULES), True, 'pages/zz/RawKeys.tsx:2 key-handler')

    def test_ui_rules_without_a_pr_every_finding_counts(self):
        checkout = self.checkout({'webviews/src/pages/zz/RawKeys.tsx': RAW_KEYS},
                                 {'webviews/src/pages/zz/clean.ts': CLEAN})
        self.assertRun(checkout.run(UI_RULES, scoped=False), True, 'pages/zz/RawKeys.tsx:2 key-handler')

    def test_warn_only_style_guards_pass_a_pr_adding_a_finding(self):
        # feat-cmux-next (CMUX_NEXT_STYLE_GUARDS=warn): the PR's own finding prints and passes.
        checkout = self.checkout({'webviews/src/pages/zz/clean.ts': CLEAN},
                                 {'webviews/src/pages/zz/RawKeys.tsx': RAW_KEYS})
        for scoped in (True, False):
            with self.subTest(scoped=scoped):
                result = checkout.run(UI_RULES, scoped=scoped, style_guards='warn')
                output = result.stdout + result.stderr
                self.assertEqual(result.returncode, 0, output)
                self.assertIn('::warning title=Style rule (warn-only)::', output)
                self.assertIn('pages/zz/RawKeys.tsx:2 key-handler', output)

    def test_coverage_base_gap_warns_on_an_unrelated_pr(self):
        checkout = self.checkout({'webviews/src/pages/zz/Orphan.tsx': ORPHAN},
                                 {'webviews/src/pages/zz/clean.ts': CLEAN})
        self.assertRun(checkout.run(COVERAGE), False, 'pages/zz/Orphan.tsx#Orphan')

    def test_coverage_pr_adding_an_uncovered_component_fails(self):
        checkout = self.checkout({'webviews/src/pages/zz/clean.ts': CLEAN},
                                 {'webviews/src/pages/zz/Orphan.tsx': ORPHAN})
        self.assertRun(checkout.run(COVERAGE), True, 'pages/zz/Orphan.tsx#Orphan')

    def test_coverage_base_gap_warns_on_a_pr_changing_the_gallery_format(self):
        # format.ts only validates entries, so editing it owns entry problems, not coverage gaps (#19699).
        fmt = (WEBVIEWS / 'src/gallery/format.ts').read_text() + '// edited\n'
        checkout = self.checkout({'webviews/src/pages/zz/Orphan.tsx': ORPHAN},
                                 {'webviews/src/gallery/format.ts': fmt})
        self.assertRun(checkout.run(COVERAGE), False, 'pages/zz/Orphan.tsx#Orphan')

    def test_coverage_pr_changing_the_entry_constructors_owns_every_finding(self):
        # componentEntry and the other constructors build the covers the coverage tests read.
        entry = (WEBVIEWS / 'src/gallery/entry.ts').read_text() + '// edited\n'
        checkout = self.checkout({'webviews/src/pages/zz/Orphan.tsx': ORPHAN},
                                 {'webviews/src/gallery/entry.ts': entry})
        self.assertRun(checkout.run(COVERAGE), True, 'pages/zz/Orphan.tsx#Orphan')

    def test_coverage_pr_changing_the_gallery_format_owns_entry_problems(self):
        settings = 'webviews/src/pages/settings/components'
        duplicate = (WEBVIEWS / 'src/pages/settings/components/ThemeTokens.gallery.tsx').read_text()
        fmt = (WEBVIEWS / 'src/gallery/format.ts').read_text() + '// edited\n'
        checkout = self.checkout({f'{settings}/AThemeTokens.gallery.tsx': duplicate},
                                 {'webviews/src/gallery/format.ts': fmt})
        self.assertRun(checkout.run(COVERAGE), True, 'pages.settings.theme-tokens: duplicate id')

    def test_coverage_pr_changing_the_check_owns_every_finding(self):
        check = (WEBVIEWS / COVERAGE).read_text() + '// edited\n'
        checkout = self.checkout({'webviews/src/pages/zz/Orphan.tsx': ORPHAN},
                                 {f'webviews/{COVERAGE}': check})
        self.assertRun(checkout.run(COVERAGE), True, 'pages/zz/Orphan.tsx#Orphan')

    def test_coverage_pr_dropping_an_allowlist_line_owns_it(self):
        allowlist = WEBVIEWS / 'test/gallery-coverage.allowlist.json'
        text = allowlist.read_text()
        listed = text.replace('"components": [', '"components": [\n    "pages/zz/Orphan.tsx#Orphan",', 1)
        checkout = self.checkout({'webviews/src/pages/zz/Orphan.tsx': ORPHAN,
                                  'webviews/test/gallery-coverage.allowlist.json': listed},
                                 {'webviews/test/gallery-coverage.allowlist.json': text})
        self.assertRun(checkout.run(COVERAGE), True, 'pages/zz/Orphan.tsx#Orphan')

    def test_coverage_pr_adding_a_duplicate_entry_id_fails(self):
        # The copy sorts before the entry it duplicates, so the id's last file is the unchanged one.
        settings = 'webviews/src/pages/settings/components'
        entry = (WEBVIEWS / 'src/pages/settings/components/ThemeTokens.gallery.tsx').read_text()
        checkout = self.checkout({f'{settings}/clean.ts': CLEAN}, {f'{settings}/AThemeTokens.gallery.tsx': entry})
        self.assertRun(checkout.run(COVERAGE), True, 'pages.settings.theme-tokens: duplicate id')

    def test_coverage_pr_adding_an_invalid_entry_id_fails_with_warn_only_style_guards(self):
        # Entry validity is not a style rule: #48230's invalid experiment id passed its own PR as a warning
        # (CMUX_NEXT_STYLE_GUARDS=warn), then reddened every web-view PR's shard 1 (#49118).
        settings = 'webviews/src/pages/settings/components'
        entry = (WEBVIEWS / 'src/pages/settings/components/ThemeTokens.gallery.tsx').read_text()
        bad = entry.replace('id: "pages.settings.theme-tokens"', 'id: "pages.settings.Theme_Tokens"', 1)
        self.assertNotEqual(bad, entry)
        checkout = self.checkout({f'{settings}/clean.ts': CLEAN}, {f'{settings}/AThemeTokens.gallery.tsx': bad})
        result = checkout.run(COVERAGE, style_guards='warn')
        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertIn('pages.settings.Theme_Tokens: the id must be dotted lower kebab case', output)

    def test_coverage_base_invalid_entry_id_warns_on_an_unrelated_pr_with_warn_only_style_guards(self):
        settings = 'webviews/src/pages/settings/components'
        entry = (WEBVIEWS / 'src/pages/settings/components/ThemeTokens.gallery.tsx').read_text()
        bad = entry.replace('id: "pages.settings.theme-tokens"', 'id: "pages.settings.Theme_Tokens"', 1)
        checkout = self.checkout({f'{settings}/AThemeTokens.gallery.tsx': bad}, {f'{settings}/clean.ts': CLEAN})
        self.assertRun(checkout.run(COVERAGE, style_guards='warn'), False,
                       'pages.settings.Theme_Tokens: the id must be dotted lower kebab case')

    def test_coverage_pr_dropping_an_owner_prefix_last_line_owns_it(self):
        allowlist = WEBVIEWS / 'test/gallery-coverage.allowlist.json'
        text = allowlist.read_text()
        owned = text.replace('"owners": {', '"owners": {\n    "pages/zz/": "lane",', 1)
        listed = owned.replace('"components": [', '"components": [\n    "pages/zz/Orphan.tsx#Orphan",', 1)
        checkout = self.checkout({'webviews/src/pages/zz/Orphan.tsx': ORPHAN,
                                  'webviews/test/gallery-coverage.allowlist.json': listed},
                                 {'webviews/src/pages/zz/Orphan.tsx': CLEAN.replace('clean', 'orphan'),
                                  'webviews/test/gallery-coverage.allowlist.json': owned})
        self.assertRun(checkout.run(COVERAGE), True, 'pages/zz/')


if __name__ == '__main__':
    unittest.main()
