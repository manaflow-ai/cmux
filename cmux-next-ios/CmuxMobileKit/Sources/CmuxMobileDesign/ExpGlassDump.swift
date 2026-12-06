#if os(iOS) && DEBUG
import QuartzCore
import UIKit

/// EXPERIMENT ONLY (not for the PR): with `-cmuxExpDump 1`, a 2 pt label whose accessibility value is
/// the window's glass layers (classes, frames, filters and their inputs, the nearest view's traits),
/// for a UI test to read and compare between composers.
public enum ExpGlassDump {
    @MainActor static var seq = 0
    @MainActor public static func install(in view: UIView) {
        guard UserDefaults.standard.integer(forKey: "cmuxExpDump") == 1 else { return }
        let label = UILabel(frame: CGRect(x: 0, y: 220, width: 2, height: 2))
        label.alpha = 0.02
        label.text = "."
        label.isAccessibilityElement = true
        label.accessibilityIdentifier = "exp.glassdump"
        view.addSubview(label)
        Task { @MainActor [weak label] in
            while true {
                try? await Task.sleep(for: .milliseconds(500))
                guard let label else { return }
                guard let window = label.window else { continue }
                let text = dump(window)
                if text != label.accessibilityValue {
                    label.accessibilityValue = text
                    seq += 1
                    for line in text.split(separator: "\n") { NSLog("EXPDUMP %d %@", seq, String(line)) }
                }
            }
        }
    }

    @MainActor public static func dump(_ window: UIWindow) -> String {
        var out: [String] = []
        if UserDefaults.standard.integer(forKey: "cmuxExpChain") == 1 {
            for id in ["terminal.composer.field", "conversation.composer.text", "chat.composer.field"] {
                guard let field = find(id, in: window) else { continue }
                out.append("CHAIN \(id)")
                var view: UIView? = field
                while let v = view {
                    let t = v.traitCollection
                    var line = "  \(NSStringFromClass(type(of: v))) \(fmt(v.convert(v.bounds, to: window)))"
                    if let g = t.value(forKey: "glassUserInterfaceStyle") { line += " g=\(g)" }
                    line += " s=\(t.userInterfaceStyle.rawValue)"
                    if v.overrideUserInterfaceStyle != .unspecified { line += " override=\(v.overrideUserInterfaceStyle.rawValue)" }
                    let inter = v.interactions.map { NSStringFromClass(type(of: $0 as AnyObject)) }
                    if !inter.isEmpty { line += " inter=\(inter)" }
                    if let scroll = v as? UIScrollView {
                        line += " scroll(bottomHidden=\(scroll.bottomEdgeEffect.isHidden) style=\(scroll.bottomEdgeEffect.style) topHidden=\(scroll.topEdgeEffect.isHidden))"
                    }
                    if let vc = v.next as? UIViewController { line += " vc=\(NSStringFromClass(type(of: vc)))" }
                    out.append(line)
                    view = v.superview
                }
            }
            edgeViews(window, window: window, out: &out)
            return out.joined(separator: "\n")
        }
        walk(window.layer, window: window, depth: 0, out: &out)
        if out.count > 900 { out = Array(out.prefix(900)) + ["(cut)"] }
        return out.joined(separator: "\n")
    }

    private static let names = ["Backdrop", "SDF", "Glass", "Portal", "Material", "Pocket", "EdgeEffect", "Shadow", "Highlight", "Rim"]

    @MainActor private static func walk(_ layer: CALayer, window: UIWindow, depth: Int, out: inout [String]) {
        let name = NSStringFromClass(type(of: layer))
        let frame = layer.convert(layer.bounds, to: window.layer)
        let filtered = !(layer.filters ?? []).isEmpty || !(layer.backgroundFilters ?? []).isEmpty || layer.compositingFilter != nil
        let named = names.contains { name.contains($0) }
        let delegateName = layer.delegate.map { NSStringFromClass(type(of: $0 as AnyObject)) } ?? "-"
        let delegateNamed = names.contains { delegateName.contains($0) }
        if (filtered || named || delegateNamed), frame.maxY > window.bounds.height * 0.35, frame.width > 1 {
            var line = "\(String(repeating: " ", count: min(depth, 30)))L \(name) d=\(delegateName) \(fmt(frame)) op=\(layer.opacity)"
            if let n = layer.name { line += " name=\(n)" }
            if layer.cornerRadius > 0 { line += " r=\(layer.cornerRadius)" }
            if let bg = layer.backgroundColor { line += " bg=\(color(bg))" }
            if layer.borderWidth > 0 { line += " border=\(layer.borderWidth)" }
            for key in ["scale", "groupName", "captureOnly", "zoom", "marginWidth", "allowsInPlaceFiltering", "effect", "contentsMultiplyColor"] {
                if let v = layer.value(forKey: key) { line += " \(key)=\(short(v))" }
            }
            line += " traits=\(traits(of: layer))"
            out.append(line)
            for (label, list) in [("f", layer.filters), ("bf", layer.backgroundFilters)] {
                for filter in list ?? [] { out.append("\(String(repeating: " ", count: min(depth, 30)))  \(label) \(filterText(filter))") }
            }
            if let comp = layer.compositingFilter { out.append("\(String(repeating: " ", count: min(depth, 30)))  cf \(filterText(comp))") }
        }
        for sub in layer.sublayers ?? [] { walk(sub, window: window, depth: depth + 1, out: &out) }
    }

    @MainActor private static func edgeViews(_ view: UIView, window: UIWindow, out: inout [String]) {
        let name = NSStringFromClass(type(of: view))
        if name.contains("ScrollEdgeEffectView") && !name.contains("TouchBlocker") {
            out.append("EDGE \(name) \(fmt(view.convert(view.bounds, to: window))) alpha=\(view.alpha) hidden=\(view.isHidden)")
        }
        for sub in view.subviews { edgeViews(sub, window: window, out: &out) }
    }

    @MainActor private static func find(_ id: String, in view: UIView) -> UIView? {
        if view.accessibilityIdentifier == id { return view }
        for sub in view.subviews { if let hit = find(id, in: sub) { return hit } }
        return nil
    }

    private static func filterText(_ filter: Any) -> String {
        guard let object = filter as? NSObject else { return short(filter) }
        var text = (object.responds(to: NSSelectorFromString("name")) ? (object.value(forKey: "name").map { "\($0)" } ?? "?") : "\(type(of: object))")
        let keysSelector = NSSelectorFromString("inputKeys")
        if object.responds(to: keysSelector), let keys = object.perform(keysSelector)?.takeUnretainedValue() as? [String] {
            for key in keys {
                if let v = object.value(forKey: key) { text += " \(key)=\(short(v))" }
            }
        }
        return text
    }

    @MainActor private static func traits(of layer: CALayer) -> String {
        var current: CALayer? = layer
        while let l = current {
            if let view = l.delegate as? UIView {
                let t = view.traitCollection
                var s = "style=\(t.userInterfaceStyle.rawValue) level=\(t.userInterfaceLevel.rawValue)"
                for key in ["_glassElevationLevel", "glassUserInterfaceStyle", "_hasGlassBackgroundStyle", "_controlsShouldAddGlass"] where t.responds(to: NSSelectorFromString(key)) {
                    if let v = t.value(forKey: key) { s += " \(key)=\(v)" }
                }
                return s + " view=\(NSStringFromClass(type(of: view)))"
            }
            current = l.superlayer
        }
        return "-"
    }

    private static func color(_ c: CGColor) -> String {
        (c.components ?? []).map { String(format: "%.3f", $0) }.joined(separator: ",")
    }

    private static func short(_ v: Any) -> String {
        var s: String
        if CFGetTypeID(v as CFTypeRef) == CGColor.typeID {
            s = "cg(" + color(v as! CGColor) + ")"
        } else {
            s = "\(v)"
        }
        s = s.replacingOccurrences(of: "\n", with: " ")
        return s.count > 160 ? String(s.prefix(160)) + "…" : s
    }

    private static func fmt(_ r: CGRect) -> String {
        String(format: "[%.1f %.1f %.1f %.1f]", r.minX, r.minY, r.width, r.height)
    }
}
#endif
