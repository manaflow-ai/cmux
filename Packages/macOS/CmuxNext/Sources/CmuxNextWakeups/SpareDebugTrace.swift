import Foundation

/// DEBUG commit only (not for merge): one stderr line per New Tab pool event, for NewTabSparePressureTests.
public func spareDbg(_ owner: AnyObject, _ what: String, stack: Bool = false) {
    let t = String(format: "%.3f", Date().timeIntervalSince1970.truncatingRemainder(dividingBy: 10000))
    var line = "SPAREDBG \(t) pool=\(String(UInt(bitPattern: ObjectIdentifier(owner).hashValue) & 0xfffff, radix: 16)) \(what)"
    if stack { line += "\n" + Thread.callStackSymbols.dropFirst(1).prefix(8).map { "SPAREDBG    " + $0 }.joined(separator: "\n") }
    FileHandle.standardError.write(Data((line + "\n").utf8))
}
