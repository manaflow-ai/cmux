// Accessibility-only driver for a running app, by visible text (for scripts/cmux-next/codex-login-hang.py).
//   ax-press PID trusted                      prints whether this process has the Accessibility grant
//   ax-press PID dump                         prints the app's AX tree (role, title, description, value)
//   ax-press PID press ANCHOR LABEL           in tree order, after the first element whose text contains ANCHOR
//                                             ("" for none), AXPress the first button whose text contains LABEL
//   ax-press PID has TEXT                     exit 0 when some element's text contains TEXT
//   ax-press PID click ANCHOR LABEL           as press, for any element that takes AXPress (a menu item, link, radio or
//                                             pop-up button too: a web page's controls)
//   ax-press PID frame ANCHOR [field:]LABEL   prints {"x":..,"y":..} the center, in its window's top-left points, of the
//                                             first element after ANCHOR whose text contains LABEL (for a real click:
//                                             a Chromium page in the window's tree does not act on AXPress)
//   ax-press PID focused TEXT                 exit 0 when the focused element's text contains TEXT
//   ax-press PID set ANCHOR LABEL             focuses the first text field after ANCHOR whose text or placeholder contains
//                                             LABEL and sets its value to $AX_VALUE (read from the environment, so a test
//                                             account's password is never in the process list)
// Exit: 0 done, 1 not found, 2 usage or no grant.
import ApplicationServices
import Foundation

let args = CommandLine.arguments
guard args.count >= 3, let pid = pid_t(args[1]) else {
    FileHandle.standardError.write("usage: ax-press PID trusted|dump|press ANCHOR LABEL|click ANCHOR LABEL|set ANCHOR LABEL|has TEXT|focused TEXT|frame ANCHOR [field:]LABEL\n".data(using: .utf8)!)
    exit(2)
}
let verb = args[2]
if verb == "trusted" { print(AXIsProcessTrusted() ? "trusted" : "untrusted"); exit(AXIsProcessTrusted() ? 0 : 2) }
guard AXIsProcessTrusted() else { print("untrusted"); exit(2) }

let app = AXUIElementCreateApplication(pid)
AXUIElementSetMessagingTimeout(app, 3.0)
AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)

func attr(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
}
func str(_ element: AXUIElement, _ name: String) -> String { (attr(element, name) as? String) ?? "" }
func text(_ e: AXUIElement) -> String {
    [str(e, "AXTitle"), str(e, "AXDescription"), str(e, "AXValue"), str(e, "AXPlaceholderValue"), str(e, "AXDOMIdentifier"), str(e, "AXIdentifier")]
        .filter { !$0.isEmpty }.joined(separator: " | ")
}
func actions(_ e: AXUIElement) -> [String] {
    var names: CFArray?
    return AXUIElementCopyActionNames(e, &names) == .success ? (names as? [String]) ?? [] : []
}
let fields: Set<String> = ["AXTextField", "AXSecureTextField", "AXTextArea", "AXComboBox"]
/// The first element after ANCHOR (tree order; "" for none) that `matches`.
func first(after anchor: String, _ matches: (AXUIElement, String) -> Bool) -> (AXUIElement?, Bool) {
    var anchored = anchor.isEmpty
    var found: AXUIElement?
    _ = walk(app, 0) { e, _ in
        let t = text(e)
        if !anchored { if t.contains(anchor) { anchored = true }; return false }
        if matches(e, t) { found = e; return true }
        return false
    }
    return (found, anchored)
}

var visited = 0
func walk(_ element: AXUIElement, _ depth: Int, _ visit: (AXUIElement, Int) -> Bool) -> Bool {
    visited += 1
    if visited > 20000 || depth > 80 { return false }
    if visit(element, depth) { return true }
    for child in (attr(element, "AXChildren") as? [AXUIElement]) ?? [] {
        if walk(child, depth + 1, visit) { return true }
    }
    return false
}

switch verb {
case "dump":
    _ = walk(app, 0) { e, d in
        let t = text(e)
        print(String(repeating: " ", count: min(d, 40)) + str(e, "AXRole") + (t.isEmpty ? "" : " \"" + String(t.prefix(160)) + "\""))
        return false
    }
case "press" where args.count >= 5:
    let anchor = args[3], label = args[4]
    var anchored = anchor.isEmpty
    var pressed: AXUIElement?
    _ = walk(app, 0) { e, _ in
        let t = text(e)
        if !anchored { if t.contains(anchor) { anchored = true }; return false }
        if str(e, "AXRole") == "AXButton" && t.contains(label) { pressed = e; return true }
        return false
    }
    guard let target = pressed else { print("notfound anchored=\(anchored) visited=\(visited)"); exit(1) }
    let result = AXUIElementPerformAction(target, kAXPressAction as CFString)
    print("pressed \(text(target)) result=\(result.rawValue)")
    exit(result == .success ? 0 : 1)
case "click" where args.count >= 5:
    let label = args[4]
    let (hit, anchored) = first(after: args[3]) { e, t in
        t.contains(label) && !fields.contains(str(e, "AXRole")) && actions(e).contains(kAXPressAction as String)
    }
    guard let target = hit else { print("notfound anchored=\(anchored) visited=\(visited)"); exit(1) }
    let result = AXUIElementPerformAction(target, kAXPressAction as CFString)
    print("clicked \(str(target, "AXRole")) \(text(target).prefix(80)) result=\(result.rawValue)")
    exit(result == .success ? 0 : 1)
case "set" where args.count >= 5:
    let label = args[4]
    guard let value = ProcessInfo.processInfo.environment["AX_VALUE"] else { print("no AX_VALUE"); exit(2) }
    let (hit, anchored) = first(after: args[3]) { e, t in fields.contains(str(e, "AXRole")) && t.contains(label) }
    guard let target = hit else { print("notfound anchored=\(anchored) visited=\(visited)"); exit(1) }
    AXUIElementSetAttributeValue(target, kAXFocusedAttribute as CFString, kCFBooleanTrue)
    let result = AXUIElementSetAttributeValue(target, kAXValueAttribute as CFString, value as CFString)
    print("set \(str(target, "AXRole")) \(str(target, "AXDOMIdentifier")) result=\(result.rawValue)")
    exit(result == .success ? 0 : 1)
case "frame" where args.count >= 5:
    // "field:LABEL" takes only a text field.
    let onlyFields = args[4].hasPrefix("field:"), label = onlyFields ? String(args[4].dropFirst(6)) : args[4]
    let (hit, anchored) = first(after: args[3]) { e, t in
        t.contains(label) && (onlyFields ? fields.contains(str(e, "AXRole")) : !["AXStaticText", "AXGroup"].contains(str(e, "AXRole")))
    }
    func point(_ e: AXUIElement, _ name: String) -> CGPoint? {
        guard let v = attr(e, name), CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var p = CGPoint.zero; return AXValueGetValue(v as! AXValue, .cgPoint, &p) ? p : nil
    }
    func size(_ e: AXUIElement) -> CGSize? {
        guard let v = attr(e, "AXSize"), CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var s = CGSize.zero; return AXValueGetValue(v as! AXValue, .cgSize, &s) ? s : nil
    }
    // An element below the page's fold (Bitwarden's region picker at the foot of its login page) is scrolled into view first.
    if let target = hit, actions(target).contains("AXScrollToVisible") {
        AXUIElementPerformAction(target, "AXScrollToVisible" as CFString)
        usleep(300_000)
    }
    guard let target = hit, let at = point(target, "AXPosition"), let sz = size(target),
          let win = attr(target, "AXWindow"), CFGetTypeID(win) == AXUIElementGetTypeID(),
          let origin = point(win as! AXUIElement, "AXPosition")
    else { print("notfound anchored=\(anchored) visited=\(visited)"); exit(1) }
    print("{\"x\": \(at.x - origin.x + sz.width / 2), \"y\": \(at.y - origin.y + sz.height / 2), \"role\": \"\(str(target, "AXRole"))\"}")
case "focused" where args.count >= 4:
    // Exit 0 when the app's focused element's text contains TEXT (a field takes keys only once it has the focus).
    var f: CFTypeRef?
    let ok = AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &f) == .success
    let t = ok && f != nil && CFGetTypeID(f!) == AXUIElementGetTypeID() ? text(f as! AXUIElement) : ""
    print(t.isEmpty ? "none" : String(t.prefix(120)))
    exit(t.contains(args[3]) ? 0 : 1)
case "has" where args.count >= 4:
    let needle = args[3]
    let found = walk(app, 0) { e, _ in text(e).contains(needle) }
    print(found ? "found" : "notfound")
    exit(found ? 0 : 1)
default:
    print("unknown verb \(verb)"); exit(2)
}
