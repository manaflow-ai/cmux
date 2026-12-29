import Foundation
import Testing
@testable import CmuxNextCrashReporting

@Suite("Wave45B CrashReporting Runtime Parity")
nonisolated struct Wave45BCrashReportingRuntimeParityTests {
    private static let refFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss Z"
        return f
    }()

    private static func refDate(_ text: String) -> Date? {
        let parts = text.split(separator: " ")
        guard parts.count == 3 else { return nil }
        let clock = parts[1].split(separator: ".", maxSplits: 1)
        guard let time = clock.first, let whole = refFormatter.date(from: "\(parts[0]) \(time) \(parts[2])") else { return nil }
        guard clock.count == 2, let fraction = Double("0." + clock[1]) else { return whole }
        return whole.addingTimeInterval(fraction)
    }

    private static func refAnonymized(_ path: String) -> String {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count > 2, parts[0].isEmpty, parts[1] == "Users" else { return path }
        var copy = parts
        copy[2] = "USER"
        return copy.joined(separator: "/")
    }

    @Test func dateParityAcrossCanonicalLeapAndMalformedInputs() {
        let dates = [
            "2026-10-27 21:03:37.6504 -0700",
            "2026-10-27 21:03:37 -0700",
            "2026-10-27 00:00:00.00 +0000",
            "2026-10-27 23:59:59.999999 +0530",
            "2024-02-29 12:34:56.123456 -0800",
            "2024-02-29 23:59:59.9 +1400",
            "2025-02-28 23:59:59.0001 -1200",
            "2025-02-29 00:00:00 +0000",
            "2000-02-29 06:07:08.5 -0000",
            "1970-01-01 00:00:00 +0000",
            "1999-12-31 23:59:59.123456789 +0000",
            "2026-10-27 21:03:37.1234567890 -0700",
            "2026-10-27 21:03:37.abc -0700",
            "2026-10-27 . -0700",
            "2026-10-27 .. -0700",
            "2026-10-27  21:03:37  -0700",
            "2026-10-27 21:03:37 GMT",
            "2026-13-01 00:00:00 +0000",
            "2026-10-27 24:00:00 +0000",
            "invalid", "",
        ]
        for s in dates {
            let expected = Self.refDate(s)
            let actual = SystemCrashReport.date(s)
            if let expected, let actual {
                #expect(abs(actual.timeIntervalSince1970 - expected.timeIntervalSince1970) < 1e-6)
            } else {
                #expect(actual == expected)
            }
        }
        // Systematic 12 months * 6 years * 4 offsets = 288 cases
        let years = [1970, 1999, 2000, 2024, 2025, 2026]
        let offsets = ["+0000", "-0700", "+0530", "+0900"]
        for yr in years {
            for mo in 1...12 {
                let mStr = mo < 10 ? "0\(mo)" : "\(mo)"
                for off in offsets {
                    let s = "\(yr)-\(mStr)-15 14:22:33.4567 \(off)"
                    let expected = Self.refDate(s)
                    let actual = SystemCrashReport.date(s)
                    if let expected, let actual {
                        #expect(abs(actual.timeIntervalSince1970 - expected.timeIntervalSince1970) < 1e-6)
                    } else {
                        #expect(actual == expected)
                    }
                }
            }
        }
    }

    @Test func anonymizedAndLastPathComponentParity() {
        let paths = [
            "", "/", "//", "///", "/Users", "/Users/", "/Users/alice",
            "/Users/alice/", "/Users/alice/Applications/cmux.app/Contents/MacOS/cmux",
            "/Users/USER/Applications/cmux.app/Contents/MacOS/cmux",
            "/Users/USER", "/Users/USERS/foo", "/Users/US/foo", "/Users/café/bin/x",
            "/Applications/cmux.app/Contents/MacOS/cmux", "Users/alice/foo",
            "/usr/lib/dyld", "/usr/lib/dyld/", "/usr/lib/dyld///", "dyld", "dyld/",
            "/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit",
            "/a/b//c", "/café/naïve/", "é/", "///é///",
        ]
        for p in paths {
            #expect(SystemCrashReport.anonymized(p) == Self.refAnonymized(p))
            #expect(SystemCrashReport.lastPathComponent(p) == (p as NSString).lastPathComponent)
        }
    }

    @Test func fullReportContentsUsesFastDateAndImageNames() throws {
        var usedImages: [String] = []
        for i in 0..<120 {
            usedImages.append(#"{"uuid":"UUID-\#(i)","base":\#(4096 * (i + 1)),"size":4096,"path":"/usr/lib/libmod\#(i).dylib","arch":"arm64"}"#)
        }
        let header = #"{"bug_type":"309","name":"cmux-helper","app_version":"1.2.3","build_version":"456"}"#
        let body = #"""
        {"procName":"cmux-helper","procPath":"/Users/alice/Applications/cmux.app/Contents/Helpers/cmux-helper",
         "procLaunch":"2026-10-27 20:00:00.1000 -0700","captureTime":"2026-10-27 21:03:37.6504 -0700",
         "faultingThread":0,"exception":{"type":"EXC_BAD_ACCESS","signal":"SIGSEGV"},
         "threads":[{"triggered":true,"frames":[{"imageIndex":0,"imageOffset":16}]}],
         "usedImages":[\#(usedImages.joined(separator: ","))]}
        """#
        let report = try #require(SystemCrashReport(data: Data("\(header)\n\(body)".utf8)))
        #expect(report.images.count == 120)
        #expect(report.images[0].name == "libmod0.dylib")
        #expect(report.images[119].name == "libmod119.dylib")
        let uptime = try #require(report.uptime)
        #expect(abs(uptime - 3817.5504) < 1e-4)
        #expect(report.isHelper(ofBundle: "/Users/bob/Applications/cmux.app", mainExecutable: "/Users/bob/Applications/cmux.app/Contents/MacOS/cmux"))
    }
}
