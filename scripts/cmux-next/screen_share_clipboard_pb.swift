// pb: read and write NSPasteboard.general for the clipboard test.
//   pb types | pb count | pb get-png OUT | pb set-png IN | pb set-files PATH... | pb get-files | pb set-text T | pb get-text
import AppKit
let pb = NSPasteboard.general
let a = CommandLine.arguments
switch a.count > 1 ? a[1] : "" {
case "types": print((pb.types ?? []).map(\.rawValue).joined(separator: " "))
case "count": print(pb.changeCount)
case "get-png":
    if let d = pb.data(forType: .png) { try! d.write(to: URL(fileURLWithPath: a[2])); print(d.count) } else { exit(1) }
case "set-png":
    let d = try! Data(contentsOf: URL(fileURLWithPath: a[2])); pb.clearContents(); pb.setData(d, forType: .png); print(pb.changeCount)
case "set-files":
    pb.clearContents(); pb.writeObjects(a.dropFirst(2).map { URL(fileURLWithPath: $0) as NSURL }); print(pb.changeCount)
case "get-files":
    let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    for u in urls { print(u.path) }
case "set-text": pb.clearContents(); pb.setString(a[2], forType: .string); print(pb.changeCount)
case "get-text": print(pb.string(forType: .string) ?? "")
default: exit(2)
}
