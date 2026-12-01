import Foundation
import AppKit
import QuartzCore
var tb = mach_timebase_info_data_t(); mach_timebase_info(&tb)
func s(_ t: UInt64) -> Double { Double(t) * Double(tb.numer) / Double(tb.denom) / 1e9 }
let ev = CGEvent(keyboardEventSource: CGEventSource(stateID: .privateState), virtualKey: 0, keyDown: true)
let ev0 = CGEvent(source: nil)
print("systemUptime", ProcessInfo.processInfo.systemUptime)
print("abs", s(mach_absolute_time()), "cont", s(mach_continuous_time()))
print("UPTIME_RAW", Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW))/1e9, "MONOTONIC_RAW", Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW))/1e9)
print("CACurrentMediaTime", CACurrentMediaTime())
print("probe ticks", ev?.timestamp ?? 0, "nsevent", ev.flatMap { NSEvent(cgEvent: $0)?.timestamp } ?? -1)
print("nil-src ticks", ev0?.timestamp ?? 0, "nsevent", ev0.flatMap { NSEvent(cgEvent: $0)?.timestamp } ?? -1)
print("sw_vers", ProcessInfo.processInfo.operatingSystemVersionString)
