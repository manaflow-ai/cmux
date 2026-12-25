#!/usr/bin/env bash
# check-display-writes.py (the display-pass audit, 2026-12-07): a view written
# from a display hook (updateLayer, viewWillDraw, draw, a layer's display or
# layout) fails, through helpers, subclass overrides and another view's marking
# setter too; a layer write, a write at state time and a closure that runs later
# pass; the baseline counts per file and ratchets down.
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "$0")/../../.." && pwd)"
CHECK="$ROOT_DIR/scripts/cmux-next/check-display-writes.py"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/cmux-check-display-writes.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

# Runs the guard on a repo root whose sources are the "path=content" pairs
# after the first argument, the baseline (may be empty).
check() {
  local baseline="$1"
  shift
  rm -rf "$tmp/repo"
  mkdir -p "$tmp/repo/scripts/cmux-next"
  printf '%b' "$baseline" > "$tmp/repo/scripts/cmux-next/display-writes-baseline.tsv"
  local pair
  for pair in "$@"; do
    mkdir -p "$tmp/repo/$(dirname "${pair%%=*}")"
    printf '%s\n' "${pair#*=}" > "$tmp/repo/${pair%%=*}"
  done
  local code=0
  python3 -I "$CHECK" "$tmp/repo" >/dev/null 2>"$tmp/err" || code=$?
  return "$code"
}
SRC=Packages/macOS/CmuxNext/Sources
A=$SRC/CmuxNextDemo/BadgeView.swift
B=$SRC/CmuxNextDemo/BadgeView+Paint.swift
C=$SRC/CmuxNextDemo/RimView.swift
pass() {
  local what="$1"
  shift
  check "$@" || { echo "FAIL: must pass: $what" >&2; cat "$tmp/err" >&2; exit 1; }
}
fail() {
  local what="$1"
  shift
  local code=0
  check "$@" || code=$?
  [[ $code -eq 1 ]] || { echo "FAIL: must fail with a finding (got $code): $what" >&2; cat "$tmp/err" >&2; exit 1; }
}
# A view class named BadgeView with the given members.
view() { printf 'import AppKit\n\nfinal class BadgeView: NSView {\n%s\n}\n' "$1"; }
PARTS='    private let icon = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private let glow = CALayer()'

# The hooks.
fail "an image tint in updateLayer" "" "$A=$(view "$PARTS
    override func updateLayer() {
        icon.contentTintColor = .labelColor
    }")"
fail "needsDisplay in viewWillDraw" "" "$A=$(view "$PARTS
    override func viewWillDraw() {
        super.viewWillDraw()
        icon.needsDisplay = true
    }")"
fail "needsLayout in draw(_:)" "" "$A=$(view "$PARTS
    override func draw(_ dirtyRect: NSRect) {
        needsLayout = true
    }")"
fail "addSubview in a layer delegate's layoutSublayers(of:)" "" "$A=$(view "$PARTS
    func layoutSublayers(of layer: CALayer) {
        addSubview(icon)
    }")"
fail "a label's text in a layer delegate's display(_:)" "" "$A=$(view "$PARTS
    func display(_ layer: CALayer) {
        label.stringValue = \"new\"
    }")"
fail "a view's needsDisplay in a layer's own layoutSublayers()" "" "$A=import AppKit

final class GlowLayer: CALayer {
    weak var owner: NSView?
    override func layoutSublayers() {
        super.layoutSublayers()
        owner?.needsDisplay = true
    }
}"

# What counts as a view write.
fail "a label's color" "" "$A=$(view "$PARTS
    override func updateLayer() {
        label.textColor = .secondaryLabelColor
    }")"
fail "isHidden on a declared view" "" "$A=$(view "$PARTS
    override func updateLayer() {
        icon.isHidden = true
    }")"
fail "isHidden of the view itself" "" "$A=$(view "$PARTS
    override func updateLayer() {
        isHidden = glow.isHidden
    }")"
fail "isHidden of the view itself, with a local of that name in another function" "" "$A=$(view "$PARTS
    func measure() -> Bool {
        var isHidden = false
        isHidden = glow.isHidden
        return isHidden
    }
    override func updateLayer() {
        isHidden = true
    }")"
fail "the frame of a subview in an array" "" "$A=$(view "    private var chips: [NSImageView] = []
    override func updateLayer() {
        chips[0].frame = bounds
    }")"
fail "the compare-first setter" "" "$A=$(view "$PARTS
    override func updateLayer() {
        icon.setTint(.labelColor)
    }")"
fail "a constraint's constant" "" "$A=$(view "$PARTS
    private var width: NSLayoutConstraint?
    override func updateLayer() {
        width?.constant = 12
    }")"
fail "removeFromSuperview" "" "$A=$(view "$PARTS
    override func updateLayer() {
        icon.removeFromSuperview()
    }")"
fail "setNeedsDisplay(rect) on a view" "" "$A=$(view "$PARTS
    override func updateLayer() {
        icon.setNeedsDisplay(icon.bounds)
    }")"

# Through the hook's own helpers.
fail "a helper called by bare name" "" "$A=$(view "$PARTS
    override func updateLayer() {
        performWithTheme { paint() }
    }
    private func paint() {
        label.textColor = .labelColor
    }")"
fail "a helper in an extension in another file" "" "$A=$(view "$PARTS
    let mark = NSImageView()
    override func updateLayer() { paintMark() }")" "$B=import AppKit

extension BadgeView {
    func paintMark() {
        mark.contentTintColor = .labelColor
    }
}"
fail "a subclass's override of the helper" "" "$A=import AppKit

class NodeView: NSView {
    override func updateLayer() { paint() }
    func paint() {}
}" "$B=import AppKit

final class TextNodeView: NodeView {
    private let label = NSTextField(labelWithString: \"\")
    override func paint() {
        label.stringValue = \"new\"
    }
}"
fail "a helper of the superclass" "" "$A=import AppKit

class RowView: NSView {
    let icon = NSImageView()
    func paintIcon() { icon.contentTintColor = .labelColor }
}" "$B=import AppKit

final class WorkspaceRow: RowView {
    override func updateLayer() { paintIcon() }
}"

# Through another view of the repo.
RIM='import AppKit

final class RimView: NSView {
    var look = 0 { didSet { if look != oldValue { needsDisplay = true } } }
    var ink: NSColor? { didSet { paint() } }
    private let fill = CALayer()
    private func paint() { fill.backgroundColor = ink?.cgColor }
    func show(_ on: Bool) { isHidden = !on }
}'
fail "a repo view's property whose observer marks it" "" "$C=$RIM" "$A=$(view "    private let rim = RimView()
    override func updateLayer() {
        rim.look = 2
    }")"
fail "a repo view's method that writes it" "" "$C=$RIM" "$A=$(view "    private let rim = RimView()
    override func updateLayer() {
        rim.show(true)
    }")"
fail "a repo view declared in a comma list" "" "$C=$RIM" "$A=$(view "    private let line = NSView(), rim = RimView()
    override func updateLayer() {
        rim.show(true)
    }")"
fail "a repo view whose name is also an argument label in the hook" "" "$C=$RIM" "$A=$(view "    private let rim = RimView()
    override func updateLayer() {
        let ink = blend(NSColor.labelColor, rim: 2)
        rim.look = ink
    }
    private func blend(_ color: NSColor, rim: Int) -> Int { rim }")"
pass "a repo view's property that paints its own layer" "" "$C=$RIM" "$A=$(view "    private let rim = RimView()
    override func updateLayer() {
        rim.ink = .labelColor
    }")"

# What is not a view write.
pass "layer colors and layer frames" "" "$A=$(view "$PARTS
    override func updateLayer() {
        layer?.backgroundColor = NSColor.clear.cgColor
        glow.frame = bounds
        glow.isHidden = true
        icon.layer?.isHidden = false
    }")"
pass "a layer reached through a view" "" "$A=$(view "    private let title = NSTextField(labelWithString: \"\")
    override func updateLayer() {
        title.textLayer.textColor = .labelColor
        title.layer?.mask?.frame = bounds
    }")"
pass "a layer's own layout" "" "$A=import AppKit

final class GlowLayer: CALayer {
    private let dot = CALayer()
    override func layoutSublayers() {
        super.layoutSublayers()
        dot.frame = bounds
        isHidden = bounds.isEmpty
    }
}"
pass "alphaValue" "" "$A=$(view "$PARTS
    override func updateLayer() {
        icon.alphaValue = 0.5
    }")"
pass "a read and a compare" "" "$A=$(view "$PARTS
    override func updateLayer() {
        if icon.isHidden == true, label.stringValue == \"x\" { glow.opacity = 0 }
    }")"
pass "a local named as a property" "" "$A=$(view "$PARTS
    override func draw(_ dirtyRect: NSRect) {
        var image = NSImage()
        image = NSImage(size: bounds.size)
        image.draw(in: bounds)
    }")"
pass "the same write where the state changes" "" "$A=$(view "$PARTS
    func configure(on: Bool) {
        icon.contentTintColor = .labelColor
        icon.isHidden = !on
        needsDisplay = true
    }
    override func layout() {
        super.layout()
        label.textColor = .labelColor
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        icon.contentTintColor = .labelColor
    }
    override func updateLayer() {
        glow.backgroundColor = NSColor.labelColor.cgColor
    }")"
pass "a closure that runs after the hook" "" "$A=$(view "$PARTS
    override func updateLayer() {
        observe { [weak self] in
            self?.needsDisplay = true
        }
        Task { @MainActor in
            icon.isHidden = true
        }
    }
    private func observe(_ change: @escaping () -> Void) {}")"
pass "an allow comment" "" "$A=$(view "$PARTS
    override func updateLayer() {
        icon.contentTintColor = .labelColor // display-write-allow: a fixture's static image, never marked again
    }")"
pass "a comment" "" "$A=$(view "$PARTS
    override func updateLayer() {
        // icon.contentTintColor = .labelColor was the old way
    }")"
pass "a block comment" "" "$A=$(view "$PARTS
    override func updateLayer() {
        /* icon.contentTintColor = .labelColor
           needsDisplay = true */
        glow.opacity = 1
    }")"
pass "a hook outside the package's sources" "" "Packages/macOS/CmuxNext/Tests/CmuxNextDemoTests/BadgeView.swift=$(view "$PARTS
    override func updateLayer() {
        icon.contentTintColor = .labelColor
    }")"

# The baseline.
ONE="$(view "$PARTS
    override func updateLayer() {
        icon.contentTintColor = .labelColor
    }")"
TWO="$(view "$PARTS
    override func updateLayer() {
        icon.contentTintColor = .labelColor
        label.textColor = .labelColor
    }")"
ROW="$A\t1\tpredates the rule\n"
pass "a baselined line" "$ROW" "$A=$ONE"
fail "one more line than the baseline" "$ROW" "$A=$TWO"
grep -q "BadgeView.swift:8: BadgeView.updateLayer(): icon.contentTintColor" "$tmp/err" || { echo "FAIL: a finding names its file, line and hook" >&2; cat "$tmp/err" >&2; exit 1; }
fail "a line moved to a file with no row" "$ROW" "$A=$(view "$PARTS")" "$C=${ONE/BadgeView/OtherView}"
# Fewer lines than the row: a note to lower it, not a refusal (the hook reads
# the installed baseline, so a refusal would refuse every push that moves a write).
pass "fewer lines than the baseline (a note to lower the row)" "$ROW" "$A=$(view "$PARTS")"
grep -q "Lower its row" "$tmp/err" || { echo "FAIL: the ratchet must say to lower the row" >&2; exit 1; }
check "x\tnot-a-number\towner\n" "$A=$(view "$PARTS")" && { echo "FAIL: a bad baseline row must be refused" >&2; exit 1; }

# Symlinked directory matching .swift extension must be skipped (not followed or crashed on),
# and a non-trigger superclass file must still be loaded lazily on demand.
ext_dir="$tmp/external-swift"
mkdir -p "$ext_dir"
cat > "$ext_dir/Leak.swift" <<'EOF'
import AppKit
final class LeakView: NSView {
    override func updateLayer() { needsDisplay = true }
}
EOF
sym_root="$tmp/sym-repo"
rm -rf "$sym_root"
mkdir -p "$sym_root/Packages/macOS/CmuxNext/Sources/CmuxNextDemo" "$sym_root/scripts/cmux-next"
ln -s "$ext_dir" "$sym_root/Packages/macOS/CmuxNext/Sources/CmuxNextDemo/Linked.swift"
cat > "$sym_root/Packages/macOS/CmuxNext/Sources/CmuxNextDemo/BaseNoTrigger.swift" <<'EOF'
import AppKit
class BaseNoTrigger: NSView {
    func markDirty() { needsDisplay = true }
}
EOF
cat > "$sym_root/Packages/macOS/CmuxNext/Sources/CmuxNextDemo/SubTrigger.swift" <<'EOF'
import AppKit
final class SubTrigger: BaseNoTrigger {
    override func updateLayer() { markDirty() }
}
EOF
if python3 "$CHECK" "$sym_root" > "$tmp/out" 2> "$tmp/err"; then
    echo "FAIL: lazy non-trigger superclass helper write must be caught" >&2
    exit 1
fi
grep -q "BaseNoTrigger.swift" "$tmp/err" || { echo "FAIL: expected BaseNoTrigger.swift in stderr" >&2; cat "$tmp/err" >&2; exit 1; }
grep -q "Leak.swift" "$tmp/err" && { echo "FAIL: symlinked dir Leak.swift must not be scanned" >&2; cat "$tmp/err" >&2; exit 1; }

python3 - "$CHECK" <<'PY'
import ast, importlib.util, sys
from pathlib import Path
from unittest import mock

script = Path(sys.argv[1])
ast.parse(script.read_text(encoding="utf-8"), str(script), feature_version=(3, 9))
spec = importlib.util.spec_from_file_location("cdw_mod", script)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

fake_ok = mock.MagicMock()
fake_ctx = mock.MagicMock()
fake_ctx.Pool.return_value = fake_ok
with mock.patch.object(mod.multiprocessing, "get_context", return_value=fake_ctx):
    with mod._managed_fork_pool(2) as p:
        assert p is fake_ok
fake_ok.close.assert_called_once()
fake_ok.terminate.assert_not_called()
fake_ok.join.assert_called_once()

fake_err = mock.MagicMock()
fake_ctx.Pool.return_value = fake_err
with mock.patch.object(mod.multiprocessing, "get_context", return_value=fake_ctx):
    try:
        with mod._managed_fork_pool(2) as p:
            assert p is fake_err
            raise KeyboardInterrupt("stop")
    except KeyboardInterrupt:
        pass
fake_err.terminate.assert_called_once()
fake_err.close.assert_not_called()
fake_err.join.assert_called_once()
PY

echo "check-display-writes tests: ok"
